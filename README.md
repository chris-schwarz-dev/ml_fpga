# MNIST FPGA Inference Accelerator

MLP inference accelerator for MNIST, targeting the Tang Nano 20K (Gowin
GW2AR-18C). Full architecture decisions and tradeoffs: [`docs/design.md`](docs/design.md).
Project conventions: [`CLAUDE.md`](CLAUDE.md).

Pipeline: PyTorch MLP → PTQ to INT8 → RTL compiler (parameters + `$readmemh`
weight files) → Yosys/nextpnr-himbaechel → bitstream → UART test harness.

## Layout

```
python/     training + quantization (this stage is implemented)
rtl/        Verilog (neuron -> layer -> network), not started yet
docs/       design doc
```

## Python: train + quantize

```
cd python
python3 -m venv .venv && source .venv/bin/activate
pip install -e .

python -m mnist_fpga.train        # downloads MNIST into python/data/, trains fp32 MLP
python -m mnist_fpga.quantize     # PTQ to INT8, reports fp32 vs int8 accuracy
```

Checkpoints land in `python/checkpoints/` (`mlp_fp32.pt`, `mlp_int8.pt`), both
gitignored. See `python -m mnist_fpga.train --help` for architecture/downsample
knobs.

For the exploration notebook: `pip install -e ".[notebook]"`, then
`jupyter notebook notebooks/01_train_mnist.ipynb`.
