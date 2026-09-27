"""Export the RTL-exact INT8 weights (checkpoints/mlp_int8_hw.npz) and the
full MNIST test split, quantized identically to quantize.py, as flat
little-endian binary files for tools/gpu_int8_benchmark.cu to mmap/read
directly (no npy/zip or torch dependency needed on the CUDA side).

This is what makes the CUDA benchmark a fair comparison against the FPGA:
same weights (checkpoints/mlp_int8_hw.npz -- the exact file compile.py reads
to build rtl/generated/*.hex), same input quantization (quantize_input, the
same function quantize.py used to produce the reported int8_acc), same
10,000-image MNIST test split the accelerator's accuracy number and the
board's images.hex/labels.hex were drawn from.

Usage (run from repo root, needs the WSL venv with torch+torchvision):
    python tools/export_int8_test_data.py [--out python/checkpoints/int8_export]
"""

from __future__ import annotations

import argparse
import sys
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "python" / "src"))
from mnist_fpga.datasets import get_mnist_loaders  # noqa: E402
from mnist_fpga.quantize import collect  # noqa: E402


def main() -> None:
    p = argparse.ArgumentParser()
    p.add_argument("--checkpoint", type=Path, default=Path("python/checkpoints/mlp_int8_hw.npz"))
    p.add_argument("--data-dir", type=Path, default=Path("python/data"))
    p.add_argument("--out", type=Path, default=Path("python/checkpoints/int8_export"))
    args = p.parse_args()

    npz = np.load(args.checkpoint)
    downsample = int(npz["downsample"])
    shifts = npz["shifts"].astype(np.int32)

    _, _, test_loader = get_mnist_loaders(str(args.data_dir), downsample=downsample, batch_size=256)
    x_test, y_test = collect(test_loader)  # int64, quantized 0..127 pixels; int64 labels
    n_images, in_dim = x_test.shape
    print(f"test set: {n_images} images, {in_dim} pixels each (downsample={downsample})")

    args.out.mkdir(parents=True, exist_ok=True)

    def dump(name: str, arr: np.ndarray) -> None:
        arr.tofile(args.out / name)
        print(f"  {name}: shape={arr.shape} dtype={arr.dtype} -> {arr.nbytes} bytes")

    for n in (1, 2, 3):
        dump(f"w{n}.bin", npz[f"w{n}"].astype(np.int8))
        dump(f"b{n}.bin", npz[f"b{n}"].astype(np.int32))
    dump("shifts.bin", shifts)
    dump("images.bin", x_test.astype(np.int8))  # pixels are 0..127, fits signed int8
    dump("labels.bin", y_test.astype(np.int32))

    dims = np.array([in_dim, npz["w1"].shape[0], npz["w2"].shape[0], npz["w3"].shape[0], n_images], dtype=np.int32)
    dump("dims.bin", dims)  # [in_dim, hidden1, hidden2, num_classes, n_images]

    print(f"\nstored int8_acc (from quantize.py, hardware-exact NumPy model): {float(npz['int8_acc']):.4f}")
    print(f"wrote export to {args.out}")


if __name__ == "__main__":
    main()
