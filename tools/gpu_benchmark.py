"""Throughput benchmark for the trained MLP on a CUDA GPU, for comparison
against the FPGA accelerator's measured cycle counts (see docs/build_log.md).

Two configurations, mirroring the FPGA's two benchmarking regimes (see
docs/design.md §12):

- single: batch size 1, one inference at a time, host-synchronized after
  every call. This is the GPU analogue of the FPGA processing one image at
  a time through a single instantiated network.
- batched: sweep batch size upward until doubling it stops improving
  images/sec (throughput plateau). A batched matmul over N independent rows
  through the same weights *is* N copies of the network evaluated in
  parallel (that's how a GPU realizes "many networks at once" for a
  same-shape workload) -- there is no separate, faster way to instantiate
  more physical model copies than to grow the batch dimension of one model.

Requires a CUDA build of torch (this project trains under WSL2; run this
script there with `source ~/venvs/mnist_fpga/bin/activate`).

Usage:
    python tools/gpu_benchmark.py [--checkpoint python/checkpoints/mlp_fp32.pt]
"""

from __future__ import annotations

import argparse
import sys
import time
from pathlib import Path

import torch

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "python" / "src"))
from mnist_fpga.models import MLP  # noqa: E402


def load_model(checkpoint_path: Path, device: torch.device) -> MLP:
    ckpt = torch.load(checkpoint_path, map_location="cpu")
    model = MLP(ckpt["input_dim"], ckpt["hidden_dims"])
    model.load_state_dict(ckpt["state_dict"])
    model.eval()
    model.to(device)
    return model, ckpt["input_dim"]


@torch.no_grad()
def bench_single(model: MLP, input_dim: int, device: torch.device, iters: int) -> float:
    x = torch.randn(1, input_dim, device=device)
    for _ in range(50):  # warmup
        model(x)
    torch.cuda.synchronize()

    t0 = time.perf_counter()
    for _ in range(iters):
        model(x)
        torch.cuda.synchronize()  # matches FPGA's one-at-a-time regime: no queuing ahead
    t1 = time.perf_counter()

    elapsed = t1 - t0
    return iters / elapsed  # images/sec


@torch.no_grad()
def bench_batch(model: MLP, input_dim: int, device: torch.device, batch_size: int, iters: int) -> float:
    x = torch.randn(batch_size, input_dim, device=device)
    for _ in range(10):
        model(x)
    torch.cuda.synchronize()

    t0 = time.perf_counter()
    for _ in range(iters):
        model(x)
    torch.cuda.synchronize()
    t1 = time.perf_counter()

    elapsed = t1 - t0
    return (iters * batch_size) / elapsed


def find_saturation(model: MLP, input_dim: int, device: torch.device) -> tuple[int, float, list[tuple[int, float]]]:
    history: list[tuple[int, float]] = []
    batch_size = 1
    best_throughput = 0.0
    best_batch = 1
    plateaued_steps = 0
    cap = 1 << 20  # 1,048,576 -- generous upper bound for a ~15k-parameter model

    while batch_size <= cap:
        iters = max(5, min(200, 20000 // batch_size))
        throughput = bench_batch(model, input_dim, device, batch_size, iters)
        history.append((batch_size, throughput))
        print(f"  batch={batch_size:>8d}  {throughput:>14,.0f} img/s")

        if throughput > best_throughput * 1.02:
            best_throughput = throughput
            best_batch = batch_size
            plateaued_steps = 0
        else:
            plateaued_steps += 1

        if plateaued_steps >= 2:
            break
        batch_size *= 4

    return best_batch, best_throughput, history


def main() -> None:
    p = argparse.ArgumentParser()
    p.add_argument("--checkpoint", type=Path, default=Path("python/checkpoints/mlp_fp32.pt"))
    p.add_argument("--single-iters", type=int, default=5000)
    args = p.parse_args()

    if not torch.cuda.is_available():
        print("CUDA not available in this torch install -- aborting.", file=sys.stderr)
        sys.exit(1)

    device = torch.device("cuda")
    print(f"GPU: {torch.cuda.get_device_name(0)}")
    print(f"torch {torch.__version__}, CUDA {torch.version.cuda}")

    model, input_dim = load_model(args.checkpoint, device)
    n_params = sum(p.numel() for p in model.parameters())
    print(f"Model: input_dim={input_dim}, params={n_params}")

    print(f"\n--- single network, batch=1, synchronized per call ({args.single_iters} iters) ---")
    single_throughput = bench_single(model, input_dim, device, args.single_iters)
    print(f"  {single_throughput:,.0f} img/s  ({1e6/single_throughput:,.1f} us/image)")

    print("\n--- batch size sweep (looking for the throughput plateau) ---")
    best_batch, best_throughput, history = find_saturation(model, input_dim, device)
    print(f"\nBest: batch={best_batch}, {best_throughput:,.0f} img/s")

    print("\n=== Summary ===")
    print(f"Single-image (batch=1):     {single_throughput:>14,.0f} img/s")
    print(f"Saturated batch (batch={best_batch}): {best_throughput:>14,.0f} img/s")
    print(f"Speedup from batching:      {best_throughput/single_throughput:>14,.1f}x")


if __name__ == "__main__":
    main()
