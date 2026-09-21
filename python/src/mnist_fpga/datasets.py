"""Dataset loading for the MNIST FPGA accelerator pipeline.

Images are downsampled before flattening: the RTL neuron fan-in cost scales
with input dimensionality (see docs/design.md §3), so raw 784-pixel MNIST is
likely too wide for the input layer. Default downsample=2 gives 14x14=196
inputs; set downsample=1 to keep the full 28x28=784 image.
"""

from __future__ import annotations

import torch
import torch.nn.functional as F
from torch.utils.data import DataLoader, random_split
from torchvision import datasets, transforms


def input_dim_for(downsample: int) -> int:
    side = 28 // downsample
    return side * side


def get_mnist_loaders(
    data_dir: str = "data",
    downsample: int = 2,
    batch_size: int = 128,
    val_split: float = 0.1,
    seed: int = 0,
) -> tuple[DataLoader, DataLoader, DataLoader]:
    tfms = [transforms.ToTensor()]
    if downsample > 1:
        tfms.append(
            transforms.Lambda(
                lambda x: F.avg_pool2d(x.unsqueeze(0), downsample).squeeze(0)
            )
        )
    transform = transforms.Compose(tfms)

    train_full = datasets.MNIST(data_dir, train=True, download=True, transform=transform)
    test = datasets.MNIST(data_dir, train=False, download=True, transform=transform)

    val_size = int(len(train_full) * val_split)
    train_size = len(train_full) - val_size
    train, val = random_split(
        train_full,
        [train_size, val_size],
        generator=torch.Generator().manual_seed(seed),
    )

    train_loader = DataLoader(train, batch_size=batch_size, shuffle=True)
    val_loader = DataLoader(val, batch_size=batch_size)
    test_loader = DataLoader(test, batch_size=batch_size)
    return train_loader, val_loader, test_loader
