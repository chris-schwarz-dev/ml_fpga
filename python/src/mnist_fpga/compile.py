"""Compiler: quantized checkpoint -> everything the RTL flow consumes.

Reads checkpoints/mlp_int8_hw.npz (written by quantize.py) and writes, into
one directory (default rtl/generated/, git-ignored):

  w1..w3.hex, b1..b3.hex   $readmemh files in layer.v's layout (rtl_hex.py)
  images.hex               N test images, one signed int8 pixel per line
  labels.hex               golden labels: reference.py's prediction per image,
                           one hex digit per line (what the RTL must output)
  truth.hex                the MNIST ground-truth labels of the same images
  model.env                shell variables for rtl/build.sh (MODEL_DIR=...)
  manifest.json            shifts, geometry, accuracies, source hash

Only NumPy is needed (MNIST is read from the raw idx files that torchvision
downloaded), so this runs on native Windows without torch.

Run from python/:  python -m mnist_fpga.compile [--num-images 8]
Then:              MODEL_DIR=rtl/generated rtl/build.sh
"""
from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path

import numpy as np

from mnist_fpga.reference import ACC_BITS, IntLayer, predict
from mnist_fpga.rtl_hex import (GEOMETRY, bias_lines, image_lines, read_images,
                                read_layer, weight_lines, write_lines)


def read_idx(path: Path) -> np.ndarray:
    raw = path.read_bytes()
    ndim = raw[3]
    shape = tuple(int.from_bytes(raw[4 + 4 * i:8 + 4 * i], "big") for i in range(ndim))
    return np.frombuffer(raw, dtype=np.uint8, offset=4 + 4 * ndim).reshape(shape)


def load_test_set(data_dir: Path, downsample: int) -> tuple[np.ndarray, np.ndarray]:
    """Test images as the RTL sees them: (10000, H*W) ints 0..127, labels.

    Same arithmetic as datasets.py + quantize.quantize_input, in float32:
    ToTensor (/255), average pooling, round(127 * p).
    """
    raw = data_dir / "MNIST" / "raw"
    img = read_idx(raw / "t10k-images-idx3-ubyte")
    lab = read_idx(raw / "t10k-labels-idx1-ubyte").astype(np.int64)
    x = img.astype(np.float32) / np.float32(255)
    if downsample > 1:
        n, side = x.shape[0], 28 // downsample
        x = x[:, : side * downsample, : side * downsample]
        x = x.reshape(n, side, downsample, side, downsample).sum(axis=(2, 4), dtype=np.float32)
        x = x / np.float32(downsample ** 2)
    x = x.reshape(x.shape[0], -1)
    return np.clip(np.round(x * 127), 0, 127).astype(np.int64), lab


def select(kind: str, n: int, truth: np.ndarray, pred: np.ndarray) -> np.ndarray:
    """Indices of the n test images to preload."""
    if kind == "first":
        return np.arange(n)
    if kind == "balanced":            # round-robin over the digits, in order
        per_class = [np.flatnonzero(truth == c) for c in range(10)]
        return np.array([per_class[i % 10][i // 10] for i in range(n)])
    # "hard": the images the INT8 model gets wrong first, then the first ones
    wrong = np.flatnonzero(pred != truth)[:n]
    rest = np.setdiff1d(np.arange(n), wrong)[: n - len(wrong)]
    return np.concatenate([wrong, rest]).astype(np.int64)


def load_model(path: Path):
    d = np.load(path)
    shifts = [int(s) for s in d["shifts"]]
    layers = []
    for n, (ni, nn, _) in enumerate(GEOMETRY):
        w, b = d[f"w{n + 1}"].astype(np.int64), d[f"b{n + 1}"].astype(np.int64)
        assert w.shape == (nn, ni), f"layer {n + 1}: weights {w.shape}, RTL expects {(nn, ni)}"
        assert b.shape == (nn,), f"layer {n + 1}: bias shape {b.shape}"
        assert -128 <= w.min() and w.max() <= 127, f"layer {n + 1}: weight outside int8"
        # keeps the 24-bit accumulator from ever wrapping (quantize.py's clamp)
        assert np.abs(b).max() + ni * 127 * 128 < 1 << (ACC_BITS - 1), f"layer {n + 1}: bias too large"
        assert 0 <= shifts[n] < ACC_BITS, f"layer {n + 1}: shift {shifts[n]}"
        layers.append(IntLayer(w, b, shifts[n], relu=n < len(GEOMETRY) - 1))
    return layers, d


def check_written(out: Path, layers, imgs: np.ndarray, labels: np.ndarray) -> None:
    """Read the files back with the independent parser and compare."""
    back = []
    for n, ((ni, nn, ws), src) in enumerate(zip(GEOMETRY, layers), start=1):
        w, b = read_layer(str(out / f"w{n}.hex"), str(out / f"b{n}.hex"), ni, nn, ws)
        assert (w == src.w).all() and (b == src.b).all(), f"layer {n} does not round-trip"
        back.append(IntLayer(w, b, src.shift, src.relu))
    got = read_images(str(out / "images.hex"), GEOMETRY[0][0])
    assert (got == imgs).all(), "images do not round-trip"
    hex_labels = np.array([int(t, 16) for t in (out / "labels.hex").read_text().split()])
    assert (predict(got, back) == hex_labels).all() and (hex_labels == labels).all()


def main() -> None:
    p = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    p.add_argument("--model", default="checkpoints/mlp_int8_hw.npz")
    p.add_argument("--data-dir", default="data")
    p.add_argument("--out", default="../rtl/generated")
    p.add_argument("--num-images", type=int, default=8, help="images preloaded in the FPGA image BRAM")
    p.add_argument("--select", choices=["first", "balanced", "hard"], default="first")
    args = p.parse_args()

    model_path, out = Path(args.model), Path(args.out)
    layers, d = load_model(model_path)
    downsample = int(d["downsample"])
    assert (28 // downsample) ** 2 == GEOMETRY[0][0], f"downsample {downsample} != {GEOMETRY[0][0]} inputs"

    x_all, y_all = load_test_set(Path(args.data_dir), downsample)
    pred_all = predict(x_all, layers)
    acc = float((pred_all == y_all).mean())
    print(f"RTL-exact test accuracy over {len(y_all)} images: {acc:.4f} (checkpoint says {float(d['int8_acc']):.4f})")
    if abs(acc - float(d["int8_acc"])) > 1e-9:
        raise SystemExit("torch-free image pipeline disagrees with quantize.py -- refusing to write")

    idx = select(args.select, args.num_images, y_all, pred_all)
    imgs, truth, labels = x_all[idx], y_all[idx], pred_all[idx]

    out.mkdir(parents=True, exist_ok=True)
    for n, ((_, _, ws), layer) in enumerate(zip(GEOMETRY, layers), start=1):
        write_lines(out / f"w{n}.hex", weight_lines(layer.w, ws))
        write_lines(out / f"b{n}.hex", bias_lines(layer.b, ws))
    write_lines(out / "images.hex", image_lines(imgs))
    write_lines(out / "labels.hex", [f"{int(v):x}" for v in labels])
    write_lines(out / "truth.hex", [f"{int(v):x}" for v in truth])
    check_written(out, layers, imgs, labels)

    n_img = len(idx)
    env = [f"MODEL_DIR={out.resolve().as_posix()}", "IMAGE_HEX=images.hex", f"NUM_IMAGES={n_img}"]
    env += [f"SHIFT{n}={l.shift}" for n, l in enumerate(layers, start=1)]
    env += [f"{k}{n}_HEX={k.lower()}{n}.hex" for k in "WB" for n in (1, 2, 3)]
    write_lines(out / "model.env", env)
    manifest = dict(
        source=model_path.name,
        source_sha256=hashlib.sha256(model_path.read_bytes()).hexdigest(),
        shifts=[l.shift for l in layers],
        geometry=GEOMETRY,
        downsample=downsample,
        num_images=n_img,
        select=args.select,
        image_indices=[int(i) for i in idx],
        golden_matches_truth=int((labels == truth).sum()),
        int8_test_acc=acc,
        fp32_test_acc=float(d["fp32_acc"]),
    )
    (out / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n")
    print(f"wrote {out}: {n_img} images ({args.select}), shifts {manifest['shifts']}, "
          f"{manifest['golden_matches_truth']}/{n_img} golden labels equal the MNIST truth")


if __name__ == "__main__":
    main()
