"""Train the fp32 MLP baseline. Run from python/: `python -m mnist_fpga.train`"""

from __future__ import annotations

import argparse
from pathlib import Path

import torch
import torch.nn as nn

from mnist_fpga.datasets import get_mnist_loaders, input_dim_for
from mnist_fpga.models import MLP


@torch.no_grad()
def evaluate(model: nn.Module, loader, device: torch.device) -> float:
    model.eval()
    correct = total = 0
    for x, y in loader:
        x, y = x.to(device), y.to(device)
        pred = model(x).argmax(1)
        correct += (pred == y).sum().item()
        total += y.numel()
    return correct / total


def main() -> None:
    p = argparse.ArgumentParser()
    p.add_argument("--data-dir", default="data")
    p.add_argument("--checkpoint-dir", default="checkpoints")
    p.add_argument("--downsample", type=int, default=2, help="28x28 -> (28/n)x(28/n)")
    p.add_argument("--hidden-dims", type=int, nargs="+", default=[64, 32])
    p.add_argument("--epochs", type=int, default=15)
    p.add_argument("--batch-size", type=int, default=128)
    p.add_argument("--lr", type=float, default=1e-3)
    args = p.parse_args()

    device = torch.device("cuda" if torch.cuda.is_available() else "cpu")
    train_loader, val_loader, test_loader = get_mnist_loaders(
        args.data_dir, downsample=args.downsample, batch_size=args.batch_size
    )

    input_dim = input_dim_for(args.downsample)
    model = MLP(input_dim, args.hidden_dims).to(device)

    opt = torch.optim.Adam(model.parameters(), lr=args.lr)
    loss_fn = nn.CrossEntropyLoss()

    for epoch in range(args.epochs):
        model.train()
        for x, y in train_loader:
            x, y = x.to(device), y.to(device)
            opt.zero_grad()
            loss = loss_fn(model(x), y)
            loss.backward()
            opt.step()
        val_acc = evaluate(model, val_loader, device)
        print(f"epoch {epoch + 1}/{args.epochs}  val_acc={val_acc:.4f}")

    test_acc = evaluate(model, test_loader, device)
    print(f"test_acc={test_acc:.4f}")

    ckpt_dir = Path(args.checkpoint_dir)
    ckpt_dir.mkdir(parents=True, exist_ok=True)
    ckpt_path = ckpt_dir / "mlp_fp32.pt"
    torch.save(
        {
            "state_dict": model.state_dict(),
            "input_dim": input_dim,
            "hidden_dims": args.hidden_dims,
            "downsample": args.downsample,
            "test_acc": test_acc,
        },
        ckpt_path,
    )
    print(f"saved {ckpt_path}")


if __name__ == "__main__":
    main()
