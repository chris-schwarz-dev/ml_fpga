"""The integer reference model must reproduce what the RTL does.

The golden labels in rtl/sim/top_tb_lab8.hex are the ones top_tb.v checks
the full RTL against (random weights with large biases, including images
that saturate), so matching them ties reference.py to the hardware.

Run from the repo root: python python/tests/test_reference.py  (or pytest)
"""
from __future__ import annotations

import sys
from pathlib import Path

import numpy as np

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "python" / "src"))

from mnist_fpga.reference import IntLayer, predict, wrap  # noqa: E402
from mnist_fpga.rtl_hex import read_images, read_layer  # noqa: E402

SIM = ROOT / "rtl" / "sim"
# (NUM_INPUTS, NUM_NEURONS, WAVE_SIZE, relu), as instantiated in network.v
LAYERS = [(196, 64, 48, True), (64, 32, 32, True), (32, 10, 10, False)]
TB_SHIFT = 12   # the testbenches use network.v's default shift everywhere


def test_matches_rtl_golden_labels():
    layers = []
    for n, (ni, nn, ws, relu) in enumerate(LAYERS, start=1):
        w, b = read_layer(str(SIM / f"network_tb_w{n}.hex"), str(SIM / f"network_tb_b{n}.hex"), ni, nn, ws)
        layers.append(IntLayer(w, b, TB_SHIFT, relu))
    imgs = read_images(str(SIM / "top_tb_img8.hex"), 196)
    golden = np.array([int(t, 16) for t in (SIM / "top_tb_lab8.hex").read_text().split()])
    assert (predict(imgs, layers) == golden).all()


def test_wrap_and_floor_shift():
    assert wrap(np.array([2**23, -(2**23) - 1]))[0] == -(2**23)
    assert wrap(np.array([-(2**23) - 1]))[0] == 2**23 - 1
    # -1 >> 1 is -1 (floor), not 0 (truncation): same as Verilog >>>
    layer = IntLayer(np.array([[1]]), np.array([0]), 1, False)
    assert predict(np.array([[-1]]), [layer]).shape == (1,)
    from mnist_fpga.reference import layer_forward
    assert layer_forward(np.array([[-1]]), layer)[0, 0] == -1


if __name__ == "__main__":
    test_matches_rtl_golden_labels()
    test_wrap_and_floor_shift()
    print("reference tests ok")
