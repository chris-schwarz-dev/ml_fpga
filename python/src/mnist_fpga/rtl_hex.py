"""$readmemh file layout of rtl/src/layer.v, as used by the RTL testbenches.

Neurons are processed in waves of WAVE_SIZE; logical neuron n is physical
slot k = n % WAVE_SIZE of wave n // WAVE_SIZE.

  weights: one WAVE_SIZE*8-bit word per (wave, input j), address
           wave*NUM_INPUTS + j; slot k's int8 weight is bits [8k +: 8]
  biases:  one WAVE_SIZE*ACC_BITS-bit word per wave; slot k's bias is
           bits [ACC_BITS*k +: ACC_BITS]
  images:  one int8 pixel per line, NUM_INPUTS lines per image

Slots past NUM_NEURONS in the last wave are don't-care (read back as 0).
"""
from __future__ import annotations

import numpy as np

from mnist_fpga.reference import ACC_BITS


def _read_words(path: str) -> list[int]:
    with open(path) as f:
        return [int(t, 16) for t in f.read().split()]


def _signed(v: int, bits: int) -> int:
    return v - (1 << bits) if v >> (bits - 1) else v


def read_layer(w_path: str, b_path: str, num_inputs: int, num_neurons: int,
               wave_size: int) -> tuple[np.ndarray, np.ndarray]:
    """-> w (num_neurons, num_inputs), b (num_neurons,), both int64."""
    words_w, words_b = _read_words(w_path), _read_words(b_path)
    w = np.zeros((num_neurons, num_inputs), dtype=np.int64)
    b = np.zeros(num_neurons, dtype=np.int64)
    for n in range(num_neurons):
        wave, k = divmod(n, wave_size)
        for j in range(num_inputs):
            w[n, j] = _signed((words_w[wave * num_inputs + j] >> (8 * k)) & 0xFF, 8)
        b[n] = _signed((words_b[wave] >> (ACC_BITS * k)) & ((1 << ACC_BITS) - 1), ACC_BITS)
    return w, b


def read_images(path: str, num_inputs: int) -> np.ndarray:
    px = np.array([_signed(v, 8) for v in _read_words(path)], dtype=np.int64)
    return px.reshape(-1, num_inputs)
