"""The compiler's hex writers must reproduce the layout the RTL testbenches
already use, byte for byte (rtl/sim/network_tb_*.hex come from the
independent generator gen_network_tb_hex.py).

Run from the repo root: python python/tests/test_compile.py  (or pytest)
"""
from __future__ import annotations

import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "python" / "src"))

from mnist_fpga.rtl_hex import (GEOMETRY, bias_lines, image_lines, read_images,  # noqa: E402
                                read_layer, weight_lines)

SIM = ROOT / "rtl" / "sim"


def test_writers_reproduce_testbench_files():
    for n, (ni, nn, ws) in enumerate(GEOMETRY, start=1):
        w, b = read_layer(str(SIM / f"network_tb_w{n}.hex"), str(SIM / f"network_tb_b{n}.hex"), ni, nn, ws)
        assert weight_lines(w, ws) == (SIM / f"network_tb_w{n}.hex").read_text().split(), f"w{n}"
        assert bias_lines(b, ws) == (SIM / f"network_tb_b{n}.hex").read_text().split(), f"b{n}"


def test_image_lines_roundtrip():
    imgs = read_images(str(SIM / "top_tb_img8.hex"), GEOMETRY[0][0])
    assert image_lines(imgs) == (SIM / "top_tb_img8.hex").read_text().split()


if __name__ == "__main__":
    test_writers_reproduce_testbench_files()
    test_image_lines_roundtrip()
    print("compile tests ok")
