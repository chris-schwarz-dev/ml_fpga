# Build/debug log

Short, dated record of problems found in synthesis, place-and-route,
simulation and the toolchain: what went wrong, why, what changed, and the
measured result. Newest last. Format rules: see `CLAUDE.md`.

## Reference configuration

Unless an entry says otherwise:

- Target: Tang Nano 20K, `--device GW2AR-LV18QN88C8/I7 --vopt family=GW2A-18C`,
  27 MHz clock (no PLL)
- Top `mnist_accelerator`, `NUM_IMAGES = 8`, network 196→64→32→10,
  `WAVE_SIZE` 48/32/10; random test weights/images from
  `rtl/sim/gen_network_tb_hex.py` / `gen_top_tb_hex.py` (utilization doesn't
  depend on the values as long as they aren't constant)
- Tools (OSS CAD Suite, Windows): Yosys 0.69+75, nextpnr-himbaechel
  0.11.1-30-g3e53a0bf, Icarus Verilog 14.0 (devel)
- Pins: `rtl/tangnano20k.cst` (clk27=4, rst_btn=88, uart_rx_pin=70,
  uart_tx_pin=69, led[0..5]=15..20); built with `rtl/build.sh` since 2026-09-26

Budget: 20,736 LUT4, 15,552 DFF, 46 BSRAM, 96 MULT9X9 (see README).

---

## 2026-09-25 — Yosys ABC9 crash (toolchain)

- **Problem**: `synth_gowin` aborts in its ABC9 step:
  `Assert 'data_start == f->tellp()' failed in backends/aiger2/aiger.cc:1078`.
  This Yosys build has no `-noabc9` flag.
- **Cause**: Yosys bug in `write_xaiger2` on this Windows build. Not
  investigated further.
- **Change**: run `synth_gowin` in two halves with classic ABC in between:
  `synth_gowin -top mnist_accelerator -run :map_luts; sort; abc -lut 4:8; clean; synth_gowin -top mnist_accelerator -json top.json -run map_cells:`
- **Result**: synthesis completes. Also: `hierarchy -chparam` on `layer`
  crashes this build (`rtlil_bufnorm.cc` assert), so use a wrapper module
  to synthesize a layer on its own. nextpnr rejects unconstrained top-level
  ports, so P&R needs a `.cst`.

## 2026-09-25 — First synthesis: doesn't fit (commit `894b24b`)

- **Problem**: placement fails (`no BELs remaining ... 'SDP'`).
  LUT4 38,933 (**187%**), BSRAM 47 (**102%**), MULT9X9 90 (93%),
  DFF 5,184 (33%).
- **Cause (LUTs)**: the three `layer`s use ~31k LUTs (layer 1 ~21.8k,
  layer 3 ~6.6k, layer 2 ~2.9k). The result latch
  `layer_out[(wave_counter*WAVE_SIZE + k)*DATA_WIDTH +: DATA_WIDTH] <= stage_out[k]`
  writes at a runtime offset, so Yosys builds a full-width shifter per
  neuron slot. Confirmed on layer 1 before mapping: 96 `$shift` (512-bit),
  48 `$lt`, 48 `$neg`, 51 `$add`.
- **Cause (BSRAM)**: `weight_bram.v` forces `ram_style = "block"` on every
  instance. Layer 1's bias memory (1152 bit × 2 words) takes **18 blocks**
  for 2,304 bits: block count scales with width. Per memory: L1 biases 18,
  L1 weights 11, L2 weights 8, L3 weights 3, result buffers 6, image 1.
- **Change**: none yet (see next entry).
- **Result**: also found in simulation: 15/16 testbenches pass;
  `relu_tb.v` misses a `;`. `uart_tb.v` is an empty stub. Simulated latency
  396 + 66 + 34 cycles per layer (~18 µs/image at 27 MHz).

## 2026-09-25 — Latch + bias-memory fixes: fits

- **Problem**: see previous entry.
- **Cause**: see previous entry.
- **Change**:
  - `layer.v`: latch loops over waves too, so every `layer_out` index is
    constant and only the enable (`wave_counter == w`) is runtime. The
    "slot exists" guard is a separate constant `if`, so Yosys doesn't
    elaborate out-of-range indices.
  - `weight_bram.v`: new `RAM_STYLE` parameter (default `"block"`);
    `layer.v` passes `"logic"` for the bias memory.
  - `relu_tb.v`: missing `;` added.
- **Result**: all 16 runnable testbenches pass. Layer 1 before mapping:
  0 `$shift`. nextpnr:

  | Resource | Before | After | % of budget |
  |---|---|---|---|
  | LUT4 | 38,933 | **15,234** | 73% |
  | ALU | 10,044 | 9,342 | 60% |
  | DFF | 5,184 | 5,088 | 32% |
  | BSRAM | 47 | **29** | 63% |
  | MULT9X9 | 90 | 90 | 93% |

  Fmax **131.73 MHz** post-route (27 MHz needed). But nextpnr exits with
  **340 hold violations** (next entry). LUTs are higher than the ~8–10k
  expected; not yet broken down (suspect: 90 neurons' 24-bit
  accumulate/bias adders).

## 2026-09-25 — False hold violations (nextpnr bug)

- **Problem**: nextpnr exits with **340 hold violations** (~-0.12 ns),
  all at BSRAM address pins (`*.w_bram.mem.*.ADB*`), e.g. a 1.63 ns
  FF → LUT → BSRAM path with a -0.12 ns pin hold requirement. That can only
  fail if the model adds a large clock skew.
- **Cause**: bug in nextpnr's Gowin timing database,
  [YosysHQ/nextpnr#1803](https://github.com/YosysHQ/nextpnr/issues/1803)
  (still in `master` as of today). In `gowin_arch_gen.py:2052`, the DP loop
  adds the port-B address checks to `sp` instead of `dp`, so every
  single-port BSRAM gets 4 duplicate hold arcs per address pin.
  Confirmed three ways:
  - a minimal design (counter FF → 512×36 BSRAM address, 9 bits, no logic)
    gives exactly 36 = 9 pins × 4 violations
  - a locally rebuilt, **unpatched** database reproduces the 36; with the
    one-line fix, 0
  - the full design with the fixed database: 0 (below)
- **Change**: `tools/build_patched_chipdb.sh` rebuilds the GW2A-18C
  database with the fix, for the installed nextpnr commit, into
  `build/chipdb/chipdb-GW2A-18C.bin` (~1 min). Use it via
  `nextpnr-himbaechel --chipdb build/chipdb/chipdb-GW2A-18C.bin ...`.
  The script aborts if the buggy line is gone (fixed upstream), in which
  case drop it. No design change: adding delay to meet a phantom hold
  check would be wrong.
- **Result**: full design (current code): nextpnr exit 0, **0 hold
  violations**, Fmax **130.75 MHz**, LUT4 15,241 (73%), ALU 9,342,
  DFF 5,088, BSRAM 29, MULT9X9 90. The generated database isn't
  byte-reproducible between runs (the installed one differs too), but it
  behaves identically: 0 violations and the same Fmax on the minimal design.

## 2026-09-26 — Pin file, build script, reset button polarity

- **Problem**: no `.cst`, no scripted build. Checking pins against Sipeed's
  TangNano-20K-example showed key S1 (pin 88) reads **1 while pressed**
  (their `uart` and `picorv32` examples both invert it), but the top had
  `rst_n_btn` (active low): on the board the design would sit in reset.
- **Cause**: confirmed from the Sipeed examples only; not yet checked on
  hardware.
- **Change**:
  - `rtl/src/mnist_accelerator.v`: port `rst_btn` (active high), inverted
    into `clk_reset_gen`; `rtl/sim/top_tb.v` drives it accordingly
  - `rtl/tangnano20k.cst`: pins from Sipeed's examples
  - `rtl/build.sh`: Yosys (split ABC) → nextpnr (patched chipdb) →
    gowin_pack → openFPGALoader (`prog` / `flash`), parameters via a
    generated wrapper
- **Result** (commit `4dfe04d` + this change, random test weights,
  `NUM_IMAGES` 8, seed 1): 17/17 testbenches pass. LUT4 15,304 (73%),
  ALU 9,388, DFF 5,141, BSRAM 29, MULT9X9 90; **0 hold violations**, Fmax
  **134.92 MHz** post-route. Critical path is now `dump_ctrl`'s byte
  select (`stage*REC_W + byte_cnt*8`, 7.41 ns), not layer 2's input mux.
  Build takes ~17 min, ~12 of it routing.

## 2026-09-26 — INT8 quantization and compiler (commits `c1a19b3`, compiler)

- **Problem**: no measured accuracy for the RTL arithmetic (int8, one
  power-of-two shift per layer, 24-bit wrapping accumulator).
- **Cause**: n/a (first measurement). Checked that the NumPy model
  `reference.py` reproduces `top_tb`'s golden labels (8/8) with the random
  test weights.
- **Change**: `quantize.py` (symmetric per-tensor int8, percentile-calibrated
  shifts + ±1 validation search), `reference.py`, `rtl_hex.py`,
  `compile.py` (weights/biases/images/labels `.hex`, `model.env`);
  `rtl/build.sh` takes `MODEL_DIR` and passes `SHIFT1..3`.
- **Result**: fp32 97.14% → INT8 **97.17%** on the 10,000 test images
  (shifts 9/8/9, no biases clamped, saturated outputs 0.075% / 0.026% / 0%
  per layer). `compile.py`'s torch-free image path gives the identical
  97.17% (checked against the checkpoint on every run); its hex writers
  reproduce `rtl/sim/network_tb_*.hex` byte for byte
  (`python/tests/test_compile.py`). Not yet simulated in RTL or built with
  the trained weights.

## 2026-09-26 — Trained weights in RTL and on the FPGA (commits `b34d43c`, this)

- **Problem**: trained model never run through the RTL or the build.
- **Cause**: n/a (first run). Checked full-chip `top_tb -DTRAINED` against
  the bit-exact NumPy labels on 3 selections; a flipped label must FAIL.
- **Change**: `top_tb.v` parameterised (files, shifts); `run_tests.sh trained`;
  `neuron.v` header comment only (ports were documented wrongly).
- **Result**: `first`, `balanced` and `hard` (8 misclassified images) all
  ALL PASS; negative test fails as expected. Build with `MODEL_DIR=rtl/generated`
  (shifts 9/8/9, 8 images, seed 1, 27 MHz): LUT4 15,917 (76%), ALU 9,650,
  DFF 5,443, BSRAM 29, MULT9X9 90; Fmax **94.73 MHz** post-route (was
  134.92 MHz with random weights; both pass 27 MHz). Cause of the Fmax
  drop unconfirmed (different netlist after constant/zero-weight
  optimisation and placement). LUT4 +613. Bitstream not yet run on a board.
