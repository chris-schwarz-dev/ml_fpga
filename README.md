# MNIST FPGA Inference Accelerator

MLP inference accelerator for MNIST, targeting the Tang Nano 20K (Gowin
GW2AR-18C). Full architecture decisions and tradeoffs: [`docs/design.md`](docs/design.md).
Project conventions: [`docs/conventions.md`](docs/conventions.md).

Goal: a small, fully-owned, and rigorously verified pipeline from a trained
model to a running bitstream — favoring measured claims over assumed ones
at every stage (see `docs/design.md` for the reasoning behind each decision
below).

## Target hardware

Tang Nano 20K (Gowin GW2AR-18C). Resource specs, verified against
[Sipeed's wiki](https://wiki.sipeed.com/hardware/en/tang/tang-nano-20k/nano-20k.html)
rather than resale listings — these are the resource budget design
decisions below are made against (see `docs/design.md` §13):

| Resource | Value |
|---|---|
| LUT4 logic cells | 20,736 |
| Flip-flops | 15,552 |
| Hardened multipliers | 48× 18×18 (hard IP, not LUT-built) |
| Block SRAM (B-SRAM) | 828 Kbit across 46 blocks (~18 Kbit/block) |
| Shadow SRAM (S-SRAM) | 41,472 bits |
| PLLs | 2 |
| Onboard SDRAM | 64 Mbit, 32-bit SDR (off-chip, separate from BSRAM) |
| I/O banks | 8 |

## Architecture

```
PyTorch model (trained, fp32)
        │  quantize (PTQ or QAT)
        ▼
Quantized model (INT8 weights/activations, per-layer scale)
        │  "compiler" script
        ▼
Generated RTL params + $readmemh weight/bias files
        │  Yosys + nextpnr-himbaechel
        ▼
Bitstream on Tang Nano 20K
        │  UART (input vectors in, results out)
        ▼
Host-side test harness compares FPGA output to golden PyTorch output
```

- **Model**: parameterized MLP (`neuron` → `layer` → `network` via
  Verilog `generate`, not hand-written per-size modules) — design.md §2–§3.
- **Quantization**: PTQ to INT8 first, QAT only if measurement shows it's
  needed — design.md §6.
- **Data loading**: weights baked into BRAM at synthesis time; a
  preloaded on-chip batch of test images enables measuring the
  accelerator's own throughput independent of the UART link — design.md §4.
- **Toolchain**: training (WSL2, PyTorch) is split from RTL sim/synthesis/
  programming (native Windows, OSS CAD Suite) to avoid USB/UART passthrough
  issues — design.md §5.

## Status

```
python/     training, INT8 quantization, bit-exact reference model, compiler
            (checkpoint -> $readmemh files) — implemented
rtl/        Verilog (neuron -> layer -> network, UART, sequencer, top level),
            testbenches (rtl/sim/run_tests.sh) and build.sh — implemented;
            trained weights pass full-chip simulation and run correctly on
            the Tang Nano 20K (see toolchain note below)
tools/      board.py UART harness — verified against real hardware
docs/       design doc, conventions, build log
```

## Verification & benchmarks

Planned methodology (full detail in `docs/design.md` §9/§12); numbers below
are filled in as each stage is actually built and measured, not in advance.

- **Accuracy**: fp32 vs. INT8 test accuracy, reported by
  `mnist_fpga.quantize` (see below).
- **Correctness**: RTL checked against the *quantized* model's own output
  via golden-reference testbenches, bottom-up (neuron → layer → network).
- **Latency/throughput**: measured two ways and compared — UART-streamed
  (end-to-end, including the host link) vs. an on-chip BRAM-loop over a
  preloaded image batch (the accelerator's own speed, isolated from UART).
  Cross-checked via simulated cycle count → real `nextpnr` `Fmax` → an
  on-chip hardware counter → an oscilloscope trace, in increasing order of
  rigor.
- **Determinism**: since the datapath has no data-dependent branching or
  feedback, every BRAM-loop inference is expected to take an identical
  cycle count regardless of input — checked per-image, not just averaged.

| Metric | fp32 | INT8 | Notes |
|---|---|---|---|
| Test accuracy | 97.14% | 97.17% | 196→64→32→10, 15 epochs; INT8 = bit-exact model of the RTL arithmetic (`mnist_fpga.reference`), shifts 9/8/9 (2026-09-26) |

| Configuration | Latency/inference | Throughput | Notes |
|---|---|---|---|
| UART-streamed | 25.84 ms mean round trip | ~39 img/s | Tang Nano 20K, 27 MHz, 115200 baud; wire time alone 19.62 ms (2026-09-27) |
| BRAM-loop | 18.67 us (504 cycles) | ~53,600 img/s | Same board/clock, preloaded 8-image batch; deterministic across images (2026-09-27) |

Real hardware requires a toolchain patch not needed for simulation: GW2A's
`MULT9X9` computes an unsigned product for any combinational (unregistered
sign input) signed multiply — apicula#544, silent in simulation. Run
`tools/patch_gowin_pack.sh` once per OSS CAD Suite install before
`rtl/build.sh prog`/`flash`. See `docs/build_log.md` (2026-09-27) for the
diagnosis.

## Python: train + quantize

```
cd python
python3 -m venv .venv && source .venv/bin/activate
pip install -e .

python -m mnist_fpga.train        # downloads MNIST into python/data/, trains fp32 MLP
python -m mnist_fpga.quantize     # hardware-matched INT8 PTQ, reports fp32 vs int8 accuracy
python tests/test_reference.py    # integer reference model vs. RTL golden labels
```

Checkpoints land in `python/checkpoints/` (`mlp_fp32.pt`, and
`mlp_int8_hw.npz`: int8 weights, int biases and per-layer shifts in the form
the RTL computes), both gitignored. The INT8 scheme is fixed by the RTL:
symmetric int8, zero-point 0, one power-of-two shift per layer (see
`mnist_fpga/quantize.py`). See `python -m mnist_fpga.train --help` for architecture/downsample
knobs.

For the exploration notebook: `pip install -e ".[notebook]"`, then
`jupyter notebook notebooks/01_train_mnist.ipynb`.
