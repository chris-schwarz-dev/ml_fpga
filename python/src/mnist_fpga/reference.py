"""Bit-exact integer model of the RTL datapath (NumPy only, no torch).

What the hardware computes per layer (rtl/src/neuron.v, sat_shift.v,
relu.v, argmax.v):

    acc = sum_i x_i * w_ji + b_j          ACC_BITS-bit two's complement,
                                          wraps (no saturation, see note)
    y_j = clamp(acc >>> shift, -128, 127) arithmetic shift = floor division
    y_j = max(y_j, 0)                     hidden layers only (ReLU)
    label = argmax(y)                     strict '>', lowest index wins ties

x, w are signed int8, b is ACC_BITS signed. The network input is the raw
signed int8 pixel stream (image_bram / UART 'I' command).

Wrapping: quantize.py keeps |sum| + |b| < 2**(ACC_BITS-1), so the wrap
never happens for weights it produces; it is modelled anyway so that this
stays exact for arbitrary test weights (rtl/sim/gen_network_tb_hex.py).
"""
from __future__ import annotations

from dataclasses import dataclass

import numpy as np

ACC_BITS = 24
DATA_MIN, DATA_MAX = -128, 127


@dataclass
class IntLayer:
    w: np.ndarray        # (out, in) int8 values, stored as int64
    b: np.ndarray        # (out,) ACC_BITS-bit values
    shift: int
    relu: bool


def wrap(v: np.ndarray, bits: int = ACC_BITS) -> np.ndarray:
    """Reduce to bits-bit two's complement, like a bits-wide register."""
    m = 1 << bits
    return ((v + (m >> 1)) % m) - (m >> 1)


def layer_forward(x: np.ndarray, layer: IntLayer) -> np.ndarray:
    """x: (batch, in) ints in [-128, 127] -> (batch, out) ints."""
    acc = wrap(x.astype(np.int64) @ layer.w.T.astype(np.int64) + layer.b.astype(np.int64))
    y = np.clip(acc >> layer.shift, DATA_MIN, DATA_MAX)   # >> on int64 is floor
    return np.maximum(y, 0) if layer.relu else y


def forward(x: np.ndarray, layers: list[IntLayer]) -> np.ndarray:
    """Last layer's int8 outputs (the logits the argmax sees)."""
    x = np.atleast_2d(x)
    for layer in layers:
        x = layer_forward(x, layer)
    return x


def predict(x: np.ndarray, layers: list[IntLayer]) -> np.ndarray:
    # np.argmax returns the first maximum, same as the RTL's strict '>'
    return forward(x, layers).argmax(axis=1)
