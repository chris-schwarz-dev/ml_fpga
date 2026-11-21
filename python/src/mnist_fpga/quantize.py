"""Post-training INT8 quantization matched to the RTL datapath
(docs/design.md §6: PTQ first, QAT only if accuracy loss proves unacceptable).

The RTL (see reference.py) fixes the scheme:
  - symmetric int8 everywhere, zero-point 0; one scale per tensor
  - per layer: y = clamp((x_q . w_q + b_q) >> shift, -128, 127), then ReLU
    on hidden layers -- the only rescale is one power-of-two shift
  - inputs: pixel in [0, 1] -> round(127 * p), so s_in = 1/127

Scales chain through the shifts: with input scale s_x and weight scale
s_w, the accumulator has scale s_x*s_w, and the layer output has scale
s_y = s_x * s_w * 2**shift, which is the next layer's s_x.

  w_q = round(W / s_w), s_w = max|W| / 127        (per tensor, no clipping)
  b_q = round(B / (s_x * s_w))                     (clamped, see below)
  shift: calibrated so the 99.99th percentile of |acc| lands near 127,
         then refined by a small grid search (+-1 per layer) on the
         validation split. The test split is only used for the report.

Bias clamp: |b_q| <= 2**23 - 1 - NUM_INPUTS*127*128 keeps the 24-bit
accumulator from wrapping for any input (inputs are 0..127 after ReLU or
pixel quantization, weights -128..127).

Run from python/: `python -m mnist_fpga.quantize`
Writes checkpoints/mlp_int8_hw.npz (w1..w3, b1..b3, shifts, scales,
accuracies), the input of the compiler script.
"""

from __future__ import annotations

import argparse
import itertools
from pathlib import Path

import numpy as np
import torch
from torch.utils.data import DataLoader, Subset

from mnist_fpga.datasets import get_mnist_loaders
from mnist_fpga.models import MLP
from mnist_fpga.reference import ACC_BITS, IntLayer, forward, predict
from mnist_fpga.train import evaluate

IN_SCALE = 1 / 127


def quantize_input(x: torch.Tensor) -> np.ndarray:
    """(batch, 1, H, W) floats in [0, 1] -> (batch, H*W) int pixels 0..127."""
    return np.clip(np.round(x.flatten(1).numpy() * 127), 0, 127).astype(np.int64)


def collect(loader) -> tuple[np.ndarray, np.ndarray]:
    xs, ys = zip(*[(quantize_input(x), y.numpy()) for x, y in loader])
    return np.concatenate(xs), np.concatenate(ys)


def linear_params(model: MLP) -> list[tuple[np.ndarray, np.ndarray]]:
    linears = [m for m in model.layers if isinstance(m, torch.nn.Linear)] + [model.output]
    return [(m.weight.detach().double().numpy(), m.bias.detach().double().numpy()) for m in linears]


def quantize_layers(params, shifts: list[int]) -> tuple[list[IntLayer], list[dict]]:
    layers, info, s_x = [], [], IN_SCALE
    for n, ((w, b), shift) in enumerate(zip(params, shifts)):
        s_w = np.abs(w).max() / 127
        w_q = np.clip(np.round(w / s_w), -128, 127).astype(np.int64)
        b_lim = 2 ** (ACC_BITS - 1) - 1 - w.shape[1] * 127 * 128
        b_raw = np.round(b / (s_x * s_w)).astype(np.int64)
        b_q = np.clip(b_raw, -b_lim, b_lim)
        relu = n < len(params) - 1
        layers.append(IntLayer(w_q, b_q, shift, relu))
        s_y = s_x * s_w * 2 ** shift
        info.append(dict(s_x=s_x, s_w=s_w, s_y=s_y, shift=shift,
                         bias_clamped=int((b_q != b_raw).sum())))
        s_x = s_y
    return layers, info


def calibrate_shifts(params, x: np.ndarray, pct: float = 99.99) -> list[int]:
    """Greedy, layer by layer: smallest shift that keeps the pct-th
    percentile of |acc| within 127 (so few outputs saturate)."""
    shifts: list[int] = []
    for n in range(len(params)):
        layers, _ = quantize_layers(params[: n + 1], shifts + [0])
        acc = forward(x, layers[:-1]) if n else x
        last = layers[-1]
        acc = acc @ last.w.T + last.b
        a = np.percentile(np.abs(acc), pct)
        shifts.append(max(0, int(np.ceil(np.log2(max(a, 1) / 127)))))
    return shifts


def accuracy(layers, x, y) -> float:
    return float((predict(x, layers) == y).mean())


def main() -> None:
    p = argparse.ArgumentParser()
    p.add_argument("--checkpoint", default="checkpoints/mlp_fp32.pt")
    p.add_argument("--data-dir", default="data")
    p.add_argument("--out", default="checkpoints/mlp_int8_hw.npz")
    p.add_argument("--calib-images", type=int, default=5000)
    p.add_argument("--calib-seed", type=int, default=0,
                   help="seed for drawing the calibration images from the training set")
    args = p.parse_args()

    ckpt = torch.load(args.checkpoint, map_location="cpu")
    model = MLP(ckpt["input_dim"], ckpt["hidden_dims"])
    model.load_state_dict(ckpt["state_dict"])
    model.eval()

    train_loader, val_loader, test_loader = get_mnist_loaders(args.data_dir, downsample=ckpt["downsample"])
    fp32_acc = evaluate(model, test_loader, torch.device("cpu"))
    print(f"fp32 test_acc={fp32_acc:.4f}")

    # calibration images: a seeded draw from the training split, so the shifts are reproducible
    # (the training loader shuffles with the global RNG, which made them change between runs)
    train_set = train_loader.dataset
    pick = np.random.default_rng(args.calib_seed).permutation(len(train_set))[: args.calib_images]
    x_cal, _ = collect(DataLoader(Subset(train_set, pick.tolist()), batch_size=train_loader.batch_size))
    x_val, y_val = collect(val_loader)
    x_test, y_test = collect(test_loader)

    params = linear_params(model)
    base = calibrate_shifts(params, x_cal)
    best = None
    for delta in itertools.product((-1, 0, 1), repeat=len(params)):
        shifts = [max(0, s + d) for s, d in zip(base, delta)]
        acc = accuracy(quantize_layers(params, shifts)[0], x_val, y_val)
        if best is None or acc > best[0] or (acc == best[0] and delta == (0,) * len(params)):
            best = (acc, shifts)
    val_acc, shifts = best
    layers, info = quantize_layers(params, shifts)
    int8_acc = accuracy(layers, x_test, y_test)

    print(f"calibrated shifts {base}, chosen {shifts} (val_acc={val_acc:.4f})")
    for n, d in enumerate(info, start=1):
        print(f"  layer {n}: s_w={d['s_w']:.3e}  s_y={d['s_y']:.3e}  shift={d['shift']}  "
              f"biases clamped={d['bias_clamped']}")
    sat = [float((np.abs(forward(x_test, layers[: n + 1])) >= 127).mean()) for n in range(len(layers))]
    print(f"  outputs at +-127 (saturated) per layer: {', '.join(f'{s:.4%}' for s in sat)}")
    print(f"int8 (hardware-exact) test_acc={int8_acc:.4f}  (delta {int8_acc - fp32_acc:+.4f})")

    out_path = Path(args.out)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    arrays = {}
    for n, layer in enumerate(layers, start=1):
        arrays[f"w{n}"], arrays[f"b{n}"] = layer.w, layer.b
    np.savez(
        out_path, **arrays,
        shifts=np.array(shifts),
        s_w=np.array([d["s_w"] for d in info]),
        s_y=np.array([d["s_y"] for d in info]),
        in_scale=IN_SCALE,
        downsample=ckpt["downsample"],
        fp32_acc=fp32_acc,
        int8_acc=int8_acc,
    )
    print(f"saved {out_path}")


if __name__ == "__main__":
    main()
