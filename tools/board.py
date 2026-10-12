"""Host-side UART harness for mnist_accelerator on the Tang Nano 20K.

Protocol (rtl/src/cmd_ctrl.v, rtl/src/dump_ctrl.v), 115200 8N1:
  'R'                  run the preloaded batch, reply = dump of NUM_IMAGES
  'I' + 196 bytes      run one streamed image (signed int8 pixels, raw),
                       reply = dump of 1 image
  dump = 0xA5, FLAGS (bit i = stage i result buffer overflowed),
         then per image, per stage (layer 1, 2, 3): 9 bytes LSB first =
         start_ts (32 bit), done_ts (32 bit), data (8 bit; the label for
         layer 3, 0 for layers 1-2). Timestamps are clock cycles.

Usage (native Windows, needs pyserial; the board shows up as two COM ports,
the UART is usually the higher-numbered one):
  python tools/board.py batch  --port COM5 --num-images 8 --labels rtl/sim/top_tb_lab8.hex
  python tools/board.py stream --port COM5 --images rtl/sim/top_tb_img8.hex --labels rtl/sim/top_tb_lab8.hex
  python tools/board.py selftest     # parser check, no board needed
Exit code 0 if every label matches the golden file (or none was given).
"""
from __future__ import annotations

import argparse
import statistics
import struct
import sys
import time

NUM_INPUTS = 196
NUM_STAGES = 3
REC_BYTES = 9
CLK_HZ = 27_000_000          # overridden by --clk-mhz for PLL builds


def dump_len(num_images: int) -> int:
    return 2 + num_images * NUM_STAGES * REC_BYTES


def parse_dump(buf: bytes, num_images: int) -> tuple[int, list[list[tuple[int, int, int]]]]:
    """-> (flags, records[img][stage] = (start_ts, done_ts, data))."""
    if len(buf) != dump_len(num_images):
        raise ValueError(f"dump is {len(buf)} bytes, expected {dump_len(num_images)}")
    if buf[0] != 0xA5:
        raise ValueError(f"bad header byte 0x{buf[0]:02x}")
    recs, pos = [], 2
    for _ in range(num_images):
        img = []
        for _ in range(NUM_STAGES):
            img.append(struct.unpack_from("<IIB", buf, pos))
            pos += REC_BYTES
        recs.append(img)
    return buf[1], recs


def read_hex(path: str) -> list[int]:
    return [int(t, 16) for t in open(path).read().split()]


def report(flags: int, recs, golden: list[int] | None, first: int = 0) -> int:
    if flags:
        print(f"WARNING: result buffer overflow flags 0x{flags:02x}")
    bad = 0
    for i, img in enumerate(recs):
        lat = [d - s for s, d, _ in img]
        label = img[-1][2]
        tag = ""
        if golden is not None:
            ok = label == golden[first + i]
            bad += not ok
            tag = "ok" if ok else f"MISMATCH (golden {golden[first + i]})"
        print(f"image {first + i:3d}: label {label}  cycles/layer {lat}  "
              f"total {img[-1][1] - img[0][0]}  {tag}")
    return bad


def open_port(port: str, timeout: float, baud: int = 115200):
    import serial  # pyserial; imported here so selftest works without it
    s = serial.Serial(port, baud, timeout=timeout)
    s.reset_input_buffer()
    return s


def read_exact(s, n: int) -> bytes:
    buf = s.read(n)
    if len(buf) != n:
        raise TimeoutError(f"got {len(buf)} of {n} bytes: {buf.hex()}")
    return buf


def cmd_batch(a) -> int:
    global CLK_HZ
    CLK_HZ = round(a.clk_mhz * 1e6)
    golden = read_hex(a.labels) if a.labels else None
    with open_port(a.port, a.timeout, a.baud) as s:
        s.write(b"R")
        flags, recs = parse_dump(read_exact(s, dump_len(a.num_images)), a.num_images)
    bad = report(flags, recs, golden)
    totals = {img[-1][1] - img[0][0] for img in recs}
    print(f"per-image total cycles: {sorted(totals)} "
          f"({'deterministic' if len(totals) == 1 else 'NOT deterministic'}), "
          f"{max(totals) / CLK_HZ * 1e6:.2f} us at {CLK_HZ / 1e6:g} MHz")
    # image period = layer-1 start to the next image's layer-1 start; with
    # overlapped layers (v2 M3) this is below the latency above
    periods = sorted({b[0][0] - a[0][0] for a, b in zip(recs, recs[1:])})
    if periods:
        span = recs[-1][-1][1] - recs[0][0][0]
        print(f"image period cycles: {periods}, batch {span} cycles for "
              f"{len(recs)} images = {span / len(recs):.1f} cycles/image "
              f"({len(recs) * CLK_HZ / span:,.0f} images/s at {CLK_HZ / 1e6:g} MHz)")
    return bad


def cmd_stream(a) -> int:
    px = read_hex(a.images)
    n = len(px) // NUM_INPUTS
    golden = read_hex(a.labels) if a.labels else None
    bad, rtts = 0, []
    with open_port(a.port, a.timeout, a.baud) as s:
        for i in range(n):
            frame = b"I" + bytes(px[i * NUM_INPUTS:(i + 1) * NUM_INPUTS])
            t0 = time.perf_counter()
            s.write(frame)
            reply = read_exact(s, dump_len(1))
            rtts.append(time.perf_counter() - t0)
            flags, recs = parse_dump(reply, 1)
            bad += report(flags, recs, golden, first=i)
    wire = (1 + NUM_INPUTS + dump_len(1)) * 10 / a.baud
    print(f"round trip: mean {statistics.mean(rtts) * 1e3:.2f} ms, "
          f"min {min(rtts) * 1e3:.2f} ms, max {max(rtts) * 1e3:.2f} ms "
          f"(UART wire time alone {wire * 1e3:.2f} ms)")
    return bad


def cmd_selftest(_a) -> int:
    recs = [[(100 + 10 * i + s, 200 + 10 * i + s, 7 if s == 2 else 0) for s in range(3)]
            for i in range(2)]
    buf = bytes([0xA5, 0x04]) + b"".join(struct.pack("<IIB", *r) for img in recs for r in img)
    flags, got = parse_dump(buf, 2)
    assert flags == 4 and got == [[tuple(r) for r in img] for img in recs], got
    assert dump_len(1) == 29
    print("selftest ok")
    return 0


def main() -> int:
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest="cmd", required=True)
    for name in ("batch", "stream"):
        q = sub.add_parser(name)
        q.add_argument("--port", required=True)
        q.add_argument("--labels", help="golden labels .hex, one per line")
        q.add_argument("--timeout", type=float, default=2.0)
        q.add_argument("--baud", type=int, default=115200,
                       help="host baud (set to f_MHz*1e6/CLKS_PER_BIT when a bitstream was "
                            "re-clocked with tools/repll.sh; default 115200)")
        if name == "batch":
            q.add_argument("--clk-mhz", type=float, default=27.0,
                           help="chip clock the bitstream was built for (default 27)")
            q.add_argument("--num-images", type=int, required=True,
                           help="NUM_IMAGES the bitstream was built with")
        else:
            q.add_argument("--images", required=True, help="image .hex, 196 bytes per image")
    sub.add_parser("selftest")
    a = p.parse_args()
    bad = {"batch": cmd_batch, "stream": cmd_stream, "selftest": cmd_selftest}[a.cmd](a)
    if bad:
        print(f"{bad} label mismatch(es)")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
