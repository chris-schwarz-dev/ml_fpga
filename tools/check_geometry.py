"""Fail when a compiled model directory does not match the layer geometry in the RTL.

Usage: python tools/check_geometry.py <model_dir> [network.v]

The compiler (python -m mnist_fpga.compile) writes manifest.json with
geometry = [[NUM_INPUTS, NUM_NEURONS, WAVE_SIZE] per layer]: the weight files are laid out in waves of
WAVE_SIZE. rtl/src/network.v instantiates one layer_ctrl per layer with the same three parameters. If they
differ, the bitstream builds and simulates but reads weights in the wrong order (2026-10-10 in
docs/build_log.md: a stale rtl/generated from v1 gave 4-5 of 8 wrong labels on the board).

Exit code 0 = match, 1 = mismatch or unreadable input.
"""
import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
INST = re.compile(r"layer_ctrl\s*#\((?P<params>[^;]*?)\)\s*u_l(?P<n>\d)\b", re.S)


def rtl_geometry(network_v: Path) -> list[list[int]]:
    text = network_v.read_text(encoding="utf-8")
    layers = {}
    for m in INST.finditer(text):
        params = dict(re.findall(r"\.(\w+)\((\d+)\)", m.group("params")))
        try:
            layers[int(m.group("n"))] = [int(params[k]) for k in ("NUM_INPUTS", "NUM_NEURONS", "WAVE_SIZE")]
        except KeyError as e:
            raise SystemExit(f"check_geometry: layer_ctrl u_l{m.group('n')} has no literal {e} in {network_v}")
    if not layers:
        raise SystemExit(f"check_geometry: no layer_ctrl instances found in {network_v}")
    return [layers[k] for k in sorted(layers)]


def main(argv: list[str]) -> int:
    if len(argv) < 2:
        print(__doc__)
        return 1
    manifest = Path(argv[1]) / "manifest.json"
    network_v = Path(argv[2]) if len(argv) > 2 else ROOT / "rtl" / "src" / "network.v"
    if not manifest.exists():
        print(f"check_geometry: {manifest} missing; run python -m mnist_fpga.compile first")
        return 1
    model = json.loads(manifest.read_text(encoding="utf-8"))["geometry"]
    rtl = rtl_geometry(network_v)
    if model != rtl:
        print("check_geometry: MISMATCH between the compiled model and the RTL")
        print(f"  {manifest}: {model}")
        print(f"  {network_v}: {rtl}   ([NUM_INPUTS, NUM_NEURONS, WAVE_SIZE] per layer)")
        print("  regenerate the model (cd python && PYTHONPATH=src python -m mnist_fpga.compile)")
        return 1
    print(f"check_geometry: model matches RTL {rtl}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
