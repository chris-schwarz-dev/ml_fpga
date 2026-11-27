# MNIST FPGA Inference Accelerator

MLP inference accelerator for MNIST, targeting the Tang Nano 20K (Gowin
GW2AR-18C). Full architecture decisions and tradeoffs: [`docs/design.md`](docs/design.md).
Project conventions: [`docs/conventions.md`](docs/conventions.md).

Goal: a small, fully-owned, and rigorously verified pipeline from a trained
model to a running bitstream — favoring measured claims over assumed ones
at every stage (see `docs/design.md` for the reasoning behind each decision
below).

## Authorship (human vs. LLM)

I wrote the core RTL modules and the Python model-to-RTL compiler (`python/src/mnist_fpga/compile.py`)
by hand, using Claude Code to find bugs and suggest improvements; the compiler was iterated on with
Claude afterwards. The goal was hands-on experience with FPGA development and a recap of my
neural-network knowledge. Later versions use Claude to iterate quickly.

## Target hardware

Tang Nano 20K (Gowin GW2AR-18C). Resource specs, verified against
[Sipeed's wiki](https://wiki.sipeed.com/hardware/en/tang/tang-nano-20k/nano-20k.html)
rather than resale listings — these are the resource budget design
decisions below are made against (see `docs/design.md` §13):

| Resource | Value |
|---|---|
| LUT4 logic cells | 20,736 |
| Flip-flops | 15,552 |
| Hardened multipliers | 48× 18×18 (hard IP, not LUT-built); each splits into two 9×9, so 96× `MULT9X9` (the INT8 lanes use 80) |
| Block SRAM (B-SRAM) | 828 Kbit across 46 blocks (~18 Kbit/block) |
| Shadow SRAM (S-SRAM) | 41,472 bits |
| PLLs | 2 |
| Onboard SDRAM | 64 Mbit, 32-bit SDR (off-chip, separate from BSRAM) |
| I/O banks | 8 |

## Architecture

The toolflow goes from a PyTorch checkpoint to a bitstream. The INT8
reference model in Python computes exactly what the RTL computes, so every
stage can be checked against the one before it:

```mermaid
flowchart LR
    TRAIN["train.py<br/>fp32 MLP 196→64→32→10"] -->|mlp_fp32.pt| QUANT["quantize.py<br/>INT8, power-of-2 shift<br/>per layer"]
    QUANT -->|mlp_int8_hw.npz| COMP["compile.py<br/>→ $readmemh files"]
    QUANT --> REF["reference.py<br/>bit-exact INT8 model"]
    COMP -->|rtl/generated/| SIM["Icarus testbenches<br/>rtl/sim/run_tests.sh"]
    COMP --> BUILD["build.sh<br/>yosys + nextpnr + gowin_pack"]
    BUILD -->|bitstream| BOARD["Tang Nano 20K"]
    BOARD <-->|UART| HOST["tools/board.py"]
    REF -. golden labels .-> SIM
    REF -. golden labels .-> HOST
```

On the chip, `mnist_accelerator.v` wires a preloaded image batch, the
network and a UART command/dump interface around one cycle counter. The
network has three `layer_ctrl` instances (one per layer, each owning its
weight and bias BRAMs) that share two arrays of multiply-accumulate lanes:
pool A (64 lanes) runs layer 1, and pool B (16 lanes) runs layers 2 and 3.
The sequencer keeps two images in flight, so layer 1 of image *i* runs
while layers 2 and 3 of image *i-1* finish:

```mermaid
flowchart LR
    RX["uart_rx → cmd_ctrl"] -->|run| SEQ["sequencer<br/>two images in flight"]
    IMG[("image_bram<br/>preloaded batch")] --> L1
    SEQ --> L1 & L2 & L3
    subgraph NET["network"]
        L1["layer_ctrl 1<br/>196→64 + weight BRAM"] <--> PA["neuron_pool A<br/>64 MAC lanes"]
        L2["layer_ctrl 2<br/>64→32"] <--> PB["neuron_pool B<br/>16 MAC lanes"]
        L3["layer_ctrl 3<br/>32→10"] <--> PB
        L3 --> AM["argmax"]
    end
    AM -->|label| RB["result_buffer<br/>label + timestamps"]
    CC["cycle_counter"] -.-> RB
    RB --> DUMP["dump_ctrl → uart_tx"]
```

Each lane is a serial MAC (`neuron.v`: one INT8 product per clock on a
registered `MULT9X9` hard multiplier), followed by a saturating
requantization shift and ReLU.

- **Model**: MLP 196→64→32→10. The building blocks (`layer_ctrl`,
  `neuron_pool`, `neuron`) are parameterized; the network itself is not:
  `network.v` instantiates the three layers with literal sizes and wave
  widths, and `neuron_pool.v` fixes `MAX_INPUTS = 196`. A different
  network means editing those literals and `rtl_hex.GEOMETRY` together;
  `rtl/build.sh` checks that a compiled model matches them
  (`tools/check_geometry.py`) — design.md §2–§3.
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
| Test accuracy | 97.14% | 97.17% | 196→64→32→10, 15 epochs; INT8 = bit-exact model of the RTL arithmetic (`mnist_fpga.reference`), shifts 9/8/9 (2026-09-26). The difference is 3 of 10,000 test images: INT8 matches fp32, it is not better |

| Configuration | Latency/inference | Throughput | Notes |
|---|---|---|---|
| UART-streamed | 25.84 ms mean round trip | ~39 img/s | Tang Nano 20K, 27 MHz, 115200 baud; wire time alone 19.62 ms (2026-09-27) |
| BRAM-loop, v1 | 18.67 us (504 cycles) | ~53,600 img/s | Same board/clock, preloaded 8-image batch; deterministic across images (2026-09-27); one image at a time, so throughput = 27 MHz / 504 cycles |
| BRAM-loop, M4, trained model | image period 203 cycles | 400,891 img/s | 8/8 correct at 90 MHz (built for 72 MHz, same placement re-clocked; 99 MHz fails) (2026-10-10) |
| BRAM-loop, M4 + `mult_reg` | image period 204 cycles | 438,296 img/s | 8/8 correct at 99 MHz, same method; 117 MHz fails (2026-10-10) |

Throughput in the last two rows is `tools/board.py`'s batch figure: 8 images
divided by the cycles from the first image's start to the last image's end,
so it includes filling and draining the two-image pipeline. Steady state is
one image per period: 99 MHz / 204 cycles ≈ 485,000 img/s for the last row
(and 90 MHz / 203 ≈ 443,000 for the one above). The batch figure is the one
measured end to end; the steady-state figure assumes the period stays 204
cycles for long batches, which an 8-image run cannot show.

The throughput gains came from the architecture (shared MAC pools, two
images in flight) and from registering the hard multiplier, which raised
the clock the board actually holds. nextpnr's timing analysis reported
127-151 MHz for every build, but the board fails well below that, so every
clock in this table was confirmed on the hardware:

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/throughput_dark.png">
  <img alt="Bar chart of measured images per second for design versions v1 (142,610 at 72 MHz) through M4 with a registered multiplier (438,296 at 99 MHz)" src="docs/assets/throughput.png">
</picture>

Chart: `python tools/plot_throughput.py`. All numbers are from
`docs/build_log.md`. The v1 to M4 bars come from the 2026-09-29 sweep
(random test weights, seed 1).

Real hardware requires a toolchain patch not needed for simulation: GW2A's
`MULT9X9` computes an unsigned product for any combinational (unregistered
sign input) signed multiply — apicula#544, silent in simulation. Run
`tools/patch_gowin_pack.sh` once per OSS CAD Suite install before
`rtl/build.sh prog`/`flash`. See `docs/build_log.md` (2026-09-27) for the
diagnosis.

## Known limitations

- **Power-of-two requantization.** Each layer rescales by an arithmetic
  right shift (one shift per layer, chosen on a validation search), not by
  a fixed-point multiplier, so the scale can only be a power of two.
  Weight scales are per tensor, not per channel.
- **Floor rounding.** The shift rounds toward minus infinity, a bias of
  about -0.5 LSB per layer; rounding to nearest would cost one constant
  added to the bias (not tried).
- **Hardware checks are short.** Every board result above is 8 images
  from one placement; a long run with many images and a checksum has not
  been done.
- **Timing analysis vs. hardware.** nextpnr reported 127-151 MHz, the board
  fails at 99-117 MHz. The cause has not been confirmed (the multiplier's
  delay in the timing model is a suspect), so the board, not the report,
  sets the clock.
- **The registered-multiplier path (`mult_reg`) is simulated only in its
  behavioural form.** On hardware it depends on the patched `gowin_pack`
  (apicula#544, above); a post-synthesis simulation with the Gowin
  primitive models has not been run.
- MLP on 14×14 MNIST only; one board (Tang Nano 20K).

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

## License

MIT, see [LICENSE](LICENSE).
