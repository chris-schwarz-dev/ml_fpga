"""MLP classifier sized to map onto the parameterized neuron/layer/network
RTL modules described in docs/design.md §3: one Linear+ReLU pair per hidden
layer, plain logits out (no softmax — argmax-invariant per §6).
"""

from __future__ import annotations

import torch.nn as nn
from torch.ao.quantization import DeQuantStub, QuantStub


class MLP(nn.Module):
    def __init__(self, input_dim: int, hidden_dims: list[int], num_classes: int = 10):
        super().__init__()
        self.quant = QuantStub()
        dims = [input_dim, *hidden_dims]
        self.layers = nn.ModuleList()
        for in_dim, out_dim in zip(dims, dims[1:]):
            self.layers.append(nn.Linear(in_dim, out_dim))
            self.layers.append(nn.ReLU())
        self.output = nn.Linear(dims[-1], num_classes)
        self.dequant = DeQuantStub()

    def forward(self, x):
        x = x.flatten(1)
        x = self.quant(x)
        for layer in self.layers:
            x = layer(x)
        x = self.output(x)
        return self.dequant(x)

    def fusable_layer_pairs(self) -> list[list[str]]:
        """[Linear, ReLU] name pairs for torch.ao.quantization.fuse_modules."""
        return [[f"layers.{i}", f"layers.{i + 1}"] for i in range(0, len(self.layers), 2)]
