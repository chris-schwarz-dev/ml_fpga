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

# (num_inputs, num_neurons, wave_size) per layer, as instantiated in
# rtl/src/network.v -- the compiler refuses a model that doesn't fit
GEOMETRY = [(196, 64, 64), (64, 32, 16), (32, 10, 10)]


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


def _pack(vals, bits: int) -> int:
    """Slot k = vals[k] in bits [bits*k +: bits] (slot 0 rightmost)."""
    word = 0
    for k, v in enumerate(vals):
        word |= (int(v) & ((1 << bits) - 1)) << (bits * k)
    return word


def weight_lines(w: np.ndarray, wave_size: int) -> list[str]:
    """(num_neurons, num_inputs) -> one hex word per (wave, input)."""
    n_out, n_in = w.shape
    waves = -(-n_out // wave_size)
    pad = np.zeros((waves * wave_size, n_in), dtype=np.int64)
    pad[:n_out] = w
    digits = wave_size * 8 // 4
    return [f"{_pack(pad[wv * wave_size:(wv + 1) * wave_size, j], 8):0{digits}x}"
            for wv in range(waves) for j in range(n_in)]


def bias_lines(b: np.ndarray, wave_size: int) -> list[str]:
    """(num_neurons,) -> one hex word per wave."""
    waves = -(-len(b) // wave_size)
    pad = np.zeros(waves * wave_size, dtype=np.int64)
    pad[: len(b)] = b
    digits = wave_size * ACC_BITS // 4
    return [f"{_pack(pad[wv * wave_size:(wv + 1) * wave_size], ACC_BITS):0{digits}x}"
            for wv in range(waves)]


def image_lines(x: np.ndarray) -> list[str]:
    """(num_images, num_inputs) int8 values -> one 2-digit pixel per line."""
    return [f"{int(v) & 0xFF:02x}" for v in x.reshape(-1)]


def write_lines(path, lines: list[str]) -> None:
    with open(path, "w", newline="\n") as f:   # LF even on Windows
        f.write("\n".join(lines) + "\n")
