"""Post-training static INT8 quantization of the trained fp32 MLP
(docs/design.md §6: PTQ first, QAT only if accuracy loss proves unacceptable).

Run from python/: `python -m mnist_fpga.quantize`
"""

from __future__ import annotations

import argparse
from pathlib import Path

import torch
import torch.ao.quantization as tq

from mnist_fpga.datasets import get_mnist_loaders
from mnist_fpga.models import MLP
from mnist_fpga.train import evaluate


@torch.no_grad()
def calibrate(model: torch.nn.Module, loader, num_batches: int) -> None:
    model.eval()
    for i, (x, _) in enumerate(loader):
        model(x)
        if i + 1 >= num_batches:
            break


def main() -> None:
    p = argparse.ArgumentParser()
    p.add_argument("--checkpoint", default="checkpoints/mlp_fp32.pt")
    p.add_argument("--data-dir", default="data")
    p.add_argument("--out", default="checkpoints/mlp_int8.pt")
    p.add_argument("--calib-batches", type=int, default=20)
    p.add_argument("--backend", default="fbgemm", choices=["fbgemm", "qnnpack"])
    args = p.parse_args()

    ckpt = torch.load(args.checkpoint, map_location="cpu")
    model = MLP(ckpt["input_dim"], ckpt["hidden_dims"])
    model.load_state_dict(ckpt["state_dict"])
    model.eval()

    train_loader, _, test_loader = get_mnist_loaders(
        args.data_dir, downsample=ckpt["downsample"]
    )

    cpu = torch.device("cpu")
    fp32_acc = evaluate(model, test_loader, cpu)
    print(f"fp32 test_acc={fp32_acc:.4f}")

    torch.backends.quantized.engine = args.backend
    model.qconfig = tq.get_default_qconfig(args.backend)
    tq.fuse_modules(model, model.fusable_layer_pairs(), inplace=True)
    tq.prepare(model, inplace=True)
    calibrate(model, train_loader, args.calib_batches)
    tq.convert(model, inplace=True)

    int8_acc = evaluate(model, test_loader, cpu)
    print(f"int8 test_acc={int8_acc:.4f}  (delta {int8_acc - fp32_acc:+.4f})")

    out_path = Path(args.out)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    torch.save(
        {
            "state_dict": model.state_dict(),
            "input_dim": ckpt["input_dim"],
            "hidden_dims": ckpt["hidden_dims"],
            "downsample": ckpt["downsample"],
            "fp32_acc": fp32_acc,
            "int8_acc": int8_acc,
            "backend": args.backend,
        },
        out_path,
    )
    print(f"saved {out_path}")


if __name__ == "__main__":
    main()
