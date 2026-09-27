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

## 2026-09-27 — First board run: 7/8 wrong labels, seed 1

- **Problem**: `MODEL_DIR=rtl/generated rtl/build.sh prog` (seed 1, 27 MHz,
  trained weights) loaded onto the Tang Nano 20K without error, but
  `tools/board.py batch --port COM4 --num-images 8 --labels
  rtl/generated/labels.hex` got only 1/8 labels right (image 2; images
  0,1,3-7 wrong). Timing was as expected and fully deterministic across the
  batch: 398/68/36 cycles/layer, 504 total, every image, at 27 MHz — i.e.
  not a UART/framing/reset problem, the run completes cleanly and on
  schedule, just with wrong answers.
- **Cause**: unconfirmed. Same netlist source passed `top_tb -DTRAINED`
  in simulation (commit `b34d43c`, all real images + negative test), so
  this is a placement/routing-stage divergence from the simulated logic,
  not an RTL bug. Prime suspect per `docs/todo.md`: apicula#541
  (seed-dependent signed-compare errors on GW2A-18C nextpnr-himbaechel
  placement). Not yet isolated further (e.g. dumping intermediate layer
  outputs, or comparing against the random-test-weight bitstream which
  hasn't been run on hardware either).
- **Change**: none yet.
- **Result**: board bring-up blocked on this mismatch. Next: rebuild with
  `SEED=2` (and other seeds) to see if the error is seed-dependent as
  apicula#541 predicts.

## 2026-09-27 — Seed 2 gives bit-identical wrong output — not apicula#541

- **Problem**: rebuilt the same trained-weight config with `SEED=2`
  (different placement: Fmax 98.13 MHz vs. 94.73 MHz at seed 1, same
  utilization). Loaded and ran fine, but produced the exact same labels
  and cycle counts as seed 1, byte for byte (398/68/36 cycles/layer, 504
  total, 1/8 correct — only image 2).
- **Cause**: rules out apicula#541 (seed-dependent signed-compare
  placement bug) as the cause, since two different placements gave
  identical wrong output. Points instead at something placement-
  independent: most likely the weight/image `$readmemh` data getting
  packed incorrectly into BSRAM `INIT` bits by the toolchain (simulation
  reads the `.hex` files directly and never exercises that packing step),
  or an RTL bug that the trained weights trigger and the random test
  weights/images don't. `argmax`'s combinational signed `>` compare
  (`rtl/src/argmax.v`, `argmax_node`) remains a suspect either way, since
  it's exactly the shape of logic apicula issues target, but nothing
  specific implicates it yet.
- **Change**: none yet.
- **Result**: next: rebuild with the *random test weights* (`rtl/sim/`
  default, `bash rtl/build.sh prog`, no `MODEL_DIR`) — this config already
  passed simulation and isolates whether the general weight/image BRAM
  path works on hardware at all, independent of the trained model's data.

## 2026-09-27 — Random test weights fail the same way; root cause found (apicula#544)

- **Problem**: rebuilt with the random test weights/images (`bash
  rtl/build.sh prog`, no `MODEL_DIR`; LUT4 15,304, Fmax 134.92 MHz,
  matching the known-good simulation build). Also only 1/8 correct
  (`rtl/sim/top_tb_lab8.hex`), different wrong labels than the trained-
  weight run but the same 398/68/36/504-cycle timing. So the bug is
  independent of both the specific weight data and the placement seed —
  it's systematic.
- **Cause**: found via `gh issue view 541/544 -R YosysHQ/apicula`.
  apicula#544: on GW2A-18C, a `MULT9X9` whose sign inputs aren't
  registered (`ASIGN_REG=0`, `BSIGN_REG=0` — i.e. a combinational signed
  multiply, which is what `neuron.v` does once per MAC cycle) computes an
  **unsigned** product regardless of `ASIGN`/`BSIGN`, because
  `gowin_pack.py`'s `set_mult9x9_attrvals` only bypasses the sign-input
  register when it *is* used, never when it isn't, leaving it in-circuit
  and unclocked. Confirmed by the issue author against real Gowin-tool
  output and a from-scratch reproducer (patched: pass; unpatched: fail).
  This matches every symptom here: deterministic, seed-independent
  (packing-stage, not placement-stage), and wrong for any negative
  weight/activation pair — i.e. almost all of them — consistent with
  ~87.5% wrong labels on both weight sets. Confirmed root cause (not
  "unconfirmed"): matches the issue's exact mechanism and this design's
  exact MULT9X9 usage (90 = 48+32+10 neuron units, one combinational
  signed multiply each, one per physical neuron — `neuron.v`).
  apicula#541 (seed-dependent signed-*compare* miscompute) is a separate,
  unrelated bug in the same toolchain; ruled out earlier by the seed-1
  vs. seed-2 test giving identical output.
- **Change**: patched
  `oss-cad-suite/lib/python3.11/site-packages/apycula/gowin_pack.py`
  (`set_mult9x9_attrvals`, ~line 3286) with the fix from apicula#544:
  when `{r}SIGN_REG` is 0, emit `CINBY_<n>`/`CINNS_<n>` `ENABLE` to bypass
  the sign register, mirroring what `set_alu54d_attrvals` already does.
  Toolchain-only change, not tracked in this repo (same category as
  `tools/build_patched_chipdb.sh`'s nextpnr chipdb patch).
- **Result**: rebuilt the trained-weight bitstream with the patched
  `gowin_pack` (same netlist/placement as the failing run, Fmax 94.73 MHz)
  and reprogrammed the board. `tools/board.py batch --num-images 8` and
  `stream` (both with `rtl/generated/labels.hex`) now pass **8/8** on real
  hardware, matching simulation exactly. Timing unchanged and
  deterministic: 398/68/36 cycles/layer, 504 total (18.67 us at 27 MHz);
  UART-streamed round trip mean 25.84 ms (wire time alone 19.62 ms). This
  confirms apicula#544 as the actual cause, not a coincidence — first
  successful board run of the accelerator with the trained model.

## 2026-09-27 — Arduino Uno CPU-baseline: garbled serial output, then clean run

- **Problem**: `arduino/mnist_uno/mnist_uno.ino` on a real Uno printed two
  clean lines (banner, `in_dim=...`) then garbage bytes for the rest of
  the output.
- **Cause**: Serial Monitor baud rate didn't match the sketch's
  `Serial.begin(115200)`. Confirmed: after setting the terminal to 115200,
  output is clean end to end. (Also added, as a general precaution and
  still in the sketch: a `free_ram()` probe and a `delay(1500)` after
  `Serial.begin()` to guard against USB-serial settling issues, and a
  per-sample progress dot in the correctness loop — none of these were
  the actual cause here.)
- **Change**: none to the model/logic; diagnostics added to
  `mnist_uno.ino` (`free_ram()`, progress dots, startup delay) stay in
  place for future runs.
- **Result**: correctness **30/30** on the embedded MNIST sample images;
  free RAM after the correctness loop: 1732 bytes (plenty of headroom out
  of 2048 total). Throughput (200 iters, one image, after 20-iter
  warmup): **65.00 ms/image**, 15.4 img/s, 1,040,078 cycles/image @
  16 MHz — the CPU-baseline datapoint at the low end of the FPGA vs. CPU
  vs. GPU comparison (see `tools/cpu_int8_benchmark.cpp`,
  `tools/gpu_int8_benchmark.cu`).
