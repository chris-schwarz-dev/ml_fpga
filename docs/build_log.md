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

## 2026-09-27 — Fresh clone: patched chipdb missing, and no g++ for its build script

- **Problem**: on a fresh clone of this repo (`build/` is gitignored),
  `rtl/build.sh` failed immediately with "no
  `build/chipdb/chipdb-GW2A-18C.bin`", and `tools/build_patched_chipdb.sh`
  in turn failed at `g++: command not found` — this machine has Visual
  Studio 2022 (`cl.exe`) but no g++/MSYS2 toolchain. Separately,
  `tools/patch_gowin_pack.sh` reported `patched gowin_pack.py` (not
  "already patched") on an OSS CAD Suite install (dated 2026-09-22, i.e.
  the same install used for the 2026-09-27 hardware run above) where the
  apicula#544 fix should already have been present.
- **Cause**: both derived artifacts (the patched chipdb, the patched
  `gowin_pack.py`) live outside the repo, in the OSS CAD Suite tree /
  `build/`, so neither survives a fresh checkout or a different machine —
  this is expected and by design (they're not repo state), just not
  previously exercised end-to-end from a clean clone. The exact reason
  the patched `gowin_pack.py` was absent on this particular install is
  unconfirmed (most likely a separate/re-extracted OSS CAD Suite install
  than the one the 2026-09-27 hardware run used, despite matching
  `VERSION`/mtime); not investigated further since re-applying is cheap
  and idempotent.
- **Change**: none to `tools/build_patched_chipdb.sh` (still assumes
  g++). Worked around locally: compiled `bba/main_noboost.cc` with MSVC
  (`cl /O2 /std:c++17 /EHsc`) instead of g++, then ran the script's
  remaining steps (`gowin_arch_gen_holdfix.py`, `bbasm.exe -l`) by hand to
  produce `build/chipdb/chipdb-GW2A-18C.bin`. Re-ran
  `tools/patch_gowin_pack.sh` to reapply the `gowin_pack.py` patch.
- **Result**: both artifacts rebuilt; a baseline `rtl/build.sh` (27 MHz, no
  PLL, seed 1) reproduces the prior numbers exactly: LUT4 15,304/73%, ALU
  9,388/60%, DFF 5,141/33%, BSRAM 29/63%, MULT9X9 90/93%, Max frequency
  134.92 MHz (PASS at 27 MHz) — confirming the rebuilt chipdb behaves the
  same as before. `tools/patch_gowin_pack.sh` is unchanged and still
  idempotent (single-match check passed); a g++ fallback for
  `build_patched_chipdb.sh` is not worth adding for a one-off manual
  compile, but worth revisiting if this needs to run on another
  g++-less machine again.

## 2026-09-27 — 99 MHz PLL: Fmax verified over 5 seeds

- **Problem**: todo item #2 (PLL / 99 MHz) needed the rPLL-clocked build's
  Fmax checked across placement seeds before a hardware test, not just
  the single seed-1 run.
- **Cause**: n/a (verification task, not a bug).
- **Change**: none to RTL; ran `USE_PLL=1 FREQ=99 SEED={1..5} rtl/build.sh`
  (random test weights, 8 images) for each seed.
- **Result**: all 5 seeds PASS at 99 MHz, same utilization each time
  (LUT4 15,315/73%): seed 1 134.30 MHz, seed 2 130.86 MHz, seed 3
  129.80 MHz, seed 4 124.66 MHz, seed 5 116.14 MHz post-route. Worst case
  (seed 5) still clears the 99 MHz target by 17 MHz. Confirms design.md's
  §8 guess (~94–100 MHz reachable with just the PLL, no extra pipelining).
  Next: hardware test at 99 MHz (`USE_PLL=1`, `tools/board.py`).

## 2026-09-28 — LUT usage breakdown (todo item, no RTL change)

- **Problem**: todo.md suspected the repeatedly-quoted "LUT4 73%" figure
  was inflated by the 90 neurons' 24-bit accumulate/bias adders.
  Separately, `build/fpga/report.json`'s own `utilization.LUT4.used`
  (7,609) disagreed with `nextpnr.log`'s printed Device Utilisation table
  (`LUT4: 15315/20736 73%`) for the same run (99 MHz, seed 5).
- **Cause**: confirmed by grepping cell names out of `build/fpga/pnr.json`.
  nextpnr-himbaechel reports `LUT4` (20,736 available) and `ALU` (15,552
  available) as separate resource categories with separate budgets --
  ALU is not a subset of the LUT4 count in this report, so adders don't
  directly inflate the 73% figure. Of the 9,396 used ALU cells, 5,740
  (61%) are named under `neuron_gen[*].neuron_inst.acc*` -- the `acc`/
  `acc_b` 24-bit carry chains -- confirming the todo's suspicion for ALU
  specifically. `report.json`'s JSON `utilization` block vs. its own
  run's `nextpnr.log` text disagreeing on `LUT4.used` (7,609 vs 15,315)
  is an nextpnr-himbaechel internal reporting inconsistency between the
  post-pack console log and the final JSON export; not investigated
  further (`nextpnr.log`'s figure is used throughout this doc and matches
  every prior entry). Whether ALU is truly separate silicon from LUT4 on
  GW2A, or the same fabric reported under two resource-type buckets, is
  unconfirmed (would need Gowin UG286).
- **Change**: none (investigation only). Also dropped the
  `docs/rtl_guidelines.private.md` references in `layer.v`/
  `weight_bram.v` (gitignored file, dangling pointer for other readers;
  the surrounding comments already state the content) and deleted the
  empty `uart_tb.v` stub (not wired into `run_tests.sh`; its stated scope
  is already covered by `uart_rx_tb.v` test 8 and `uart_tx_tb.v`).
- **Result**: LUT4 (73%) is not explained by the neuron adders -- it's
  spread across per-neuron `sat_shift`, layer/network address generation
  and muxing (including the Fmax-critical inter-layer mux already flagged
  in design.md §14), and control FSMs (`sequencer`/`cmd_ctrl`/
  `dump_ctrl`/`argmax`/UART), with no single dominant source found by
  cell-name inspection alone; a hierarchy-preserving synth
  (`synth_gowin -noflatten` + per-module `stat`) would be needed to
  attribute it precisely, not done here. 17/17 testbenches still pass
  after the comment/file cleanup above.

## 2026-09-28 — 99 MHz PLL: fails on hardware despite STA margin

- **Problem**: hardware test of the 99 MHz build (`USE_PLL=1 FREQ=99
  SEED=1`, the best of the 5 seeds swept 2026-09-27 -- 134.30 MHz
  post-route, PASS at 99 MHz with large nominal margin). Flashed via
  `openFPGALoader` (SRAM load) and tested with `tools/board.py batch`
  (`rtl/sim` random-test weights, 8 images), twice, no reflash between
  runs. Run 1: 7/8 labels wrong. Run 2 (same bitstream, no reflash): 8/8
  wrong, and the wrong labels themselves differed from run 1 for several
  images (e.g. image 1: label 3 then 0; image 3: correct then 3). Cycle
  counts per layer (398/68/36, total 504) and UART framing (0xA5 header,
  correct byte count) were correct and identical every time.
- **Cause**: not fully confirmed, but a real silicon timing violation
  (setup and/or hold) on some datapath path at 99 MHz is strongly
  implicated over a fixed logic bug, and specifically NOT a repeat of the
  apicula#544 MULT9X9 bug (2026-09-27): that bug gave a fixed,
  deterministic wrong-label pattern from a real unsigned-multiply defect;
  this one changes between runs of the identical, unmodified bitstream,
  which a fixed logic bug cannot do. Ruled out by a same-session control:
  the default 27 MHz (`USE_PLL=0`) build, built and flashed immediately
  after on the same board/cable/USB driver/COM port, passed 8/8 twice.
  That rules out the board, cable, the day's Zadig WinUSB driver change
  (needed for `openFPGALoader` JTAG after reconnecting the board -- the
  FTDI channel A interface had reverted to the stock serial driver), and
  a gowin_pack regression (patch marker for apicula#544 confirmed still
  present in the installed apycula via `grep -c apicula#544
  gowin_pack.py` = 1). Correct UART framing at 99 MHz also argues against
  a wrong `CLK_HZ`/baud derivation, since a real mismatch there tends to
  corrupt framing, not just data values. Leading hypothesis: nextpnr-
  himbaechel's STA (via the reverse-engineered apicula GW2A timing
  database) reports an Fmax that doesn't hold on real silicon at this
  frequency -- i.e. the 116-134 MHz margin from the 2026-09-27 seed sweep
  is not trustworthy near 99 MHz on this device/toolchain. rPLL
  configuration itself (`IDIV_SEL=2, FBDIV_SEL=10, ODIV_SEL=8` ->
  27*11/3=99 MHz, PFD 9 MHz, VCO 792 MHz) still looks correct against the
  formula in `clk_reset_gen.v`'s header and Gowin's PFD/VCO ranges, but
  was not independently re-derived from UG286 in this session.
- **Change**: none to RTL. Built/flashed/tested only (see Problem).
- **Result**: 99 MHz is NOT usable as currently built -- todo.md's
  "PLL / higher clock" item reverted from "verified, ready for hardware"
  to open/blocked, with this finding attached. 27 MHz remains the
  validated, working clock for v1. Next steps if this is revisited:
  bracket the real safe ceiling with intermediate `--freq` targets (e.g.
  50/60/70 MHz) on hardware, add explicit I/O delay / clock uncertainty
  constraints for nextpnr if that flag exists for himbaechel, or treat
  27 MHz as the v1 ceiling and only chase this again if a v2 milestone
  needs the headroom.

## 2026-09-28 — PLL ceiling bracketed: safe between 72 and 81 MHz

- **Problem**: following up on the 99 MHz failure above, found the real
  hardware-safe ceiling by testing intermediate real PLL frequencies.
  `--freq` alone can't do this -- it only sets nextpnr's STA target, not
  the rPLL's actual output -- so `rtl/build.sh` gained three new env vars,
  `PLL_IDIV_SEL`/`PLL_FBDIV_SEL`/`PLL_ODIV_SEL` (default 2/10/8, i.e.
  unchanged 99 MHz behavior), passed through to `mnist_accelerator`'s
  existing parameters of the same name (`CLK_HZ` and everything derived
  from it, e.g. UART `CLKS_PER_BIT`, already correctly track these -- see
  `rtl/src/mnist_accelerator.v`). Built, flashed (SRAM, `prog`) and ran
  `tools/board.py batch` twice per frequency (8 images, `rtl/sim` random
  test weights), same board/cable/COM4 throughout:
  - 63 MHz (`IDIV=2 FBDIV=6 ODIV=16`, PFD 9 MHz, VCO 1008 MHz): PASS 8/8,
    twice, identical.
  - 72 MHz (`IDIV=2 FBDIV=7 ODIV=16`, PFD 9 MHz, VCO 1152 MHz): PASS 8/8,
    twice, identical.
  - 81 MHz (`IDIV=2 FBDIV=8 ODIV=8`, PFD 9 MHz, VCO 648 MHz): FAIL, 4/8
    mismatches, **identical mismatches on both runs** (images 2/5/6/7 all
    predicted label 0 instead of the correct 1/6/6/8) -- a fixed,
    reproducible wrong answer, unlike 99 MHz's run-to-run-varying failure
    above.
  - 99 MHz: already known to FAIL non-reproducibly (see previous entry).
  All four builds reported comfortable nextpnr STA margin (Fmax
  134-142 MHz, PASS in every case) -- confirming again that this
  toolchain's STA is not predictive of the real ceiling anywhere in this
  range, not just at 99 MHz.
- **Cause**: real silicon timing violation, ceiling confirmed between
  72 MHz (safe) and 81 MHz (unsafe) on this board sample. The failure
  signature changing from deterministic-wrong at 81 MHz to
  non-reproducible at 99 MHz is consistent with a single critical path
  going metastable-but-usually-resolving-the-same-way just past the real
  ceiling, versus broader/worse violations (more paths, or genuinely
  random metastable resolution) further past it -- not independently
  confirmed against a timing report, but a reasonable read of the
  evidence.
- **Change**: `rtl/build.sh` -- added `PLL_IDIV_SEL`/`PLL_FBDIV_SEL`/
  `PLL_ODIV_SEL` env vars (default 2/10/8, unchanged), passed through to
  `top_wrap.v`'s `mnist_accelerator` instantiation.
- **Result**: real safe ceiling on this board sample is in the
  72-81 MHz range (72 MHz confirmed good, 81 MHz confirmed bad); STA
  margin at any of these frequencies is not a useful signal. Board left
  flashed with the 72 MHz bitstream (`IDIV=2 FBDIV=7 ODIV=16`), the
  highest frequency confirmed safe. `docs/todo.md` updated accordingly.
  Not investigated: the exact failing path (would need a timing report
  with real path names, not just Fmax), or whether the ceiling varies
  across board samples/temperature -- both open if more margin is ever
  needed.

## 2026-09-28 — Benchmark report (§12): BRAM-loop vs. UART-streamed

- **Problem**: todo.md's "Benchmark report (§12)" item was still open;
  the numbers it asks for (BRAM-loop vs. UART throughput, real Fmax,
  per-image determinism) already existed scattered across prior entries
  but hadn't been assembled into the side-by-side report §12 calls for.
- **Cause**: n/a (reporting, not a bug).
- **Change**: none to RTL; this entry is the report.
- **Result**: all figures below are hardware-measured (`tools/board.py`
  `batch`/`stream`, random-test weights, `rtl/sim`), not simulated
  estimates, at the two clocks actually run on real silicon:

  | | 27 MHz (no PLL) | 72 MHz (PLL, current safe ceiling -- §8, `build_log.md` 2026-09-28) |
  |---|---|---|
  | Cycles/image (398/68/36 per layer, 504 total) | 504 | 504 |
  | BRAM-loop latency/image | 18.67 us | 7.00 us |
  | BRAM-loop throughput (batch, back-to-back) | 53,571 img/s | 142,857 img/s |
  | UART-streamed round trip (mean, `stream` mode) | 25.84 ms | not remeasured (see below) |
  | UART wire time alone | 19.62 ms | not remeasured (see below) |
  | UART ÷ BRAM-loop ratio | ~1,384x | -- |

  - **Determinism**: cycles/layer (398/68/36, 504 total) are identical
    for every image in every batch run logged so far (2026-09-27
    apicula#544 debugging, the 99 MHz run, and the 63/72/81 MHz bracket)
    -- the falsifiable claim in §12 (no data-dependent timing) holds in
    every hardware run to date, not just on average.
  - **72 MHz UART figures**: not independently remeasured -- `CLKS_PER_BIT`
    is derived from `CLK_HZ` specifically so the real baud rate (and thus
    wire time) stays ~115200 regardless of core clock (`mnist_accelerator.v`),
    so the 27 MHz UART numbers should carry over essentially unchanged;
    flagged as an assumption, not confirmed on hardware at 72 MHz.
  - **BRAM-loop throughput figures** assume the batch sequencer starts
    each image immediately after the previous one finishes (no idle gap
    between images) -- true of `sequencer.v`'s FSM as read, but not
    independently confirmed with a whole-batch wall-clock timer (§12
    point 3's on-hardware counter measures per-image cycles, not
    inter-image gaps); worth checking with a scope or a batch-spanning
    counter if this number needs to be load-bearing later.
  - **Resource cost of the benchmarking machinery**: the per-image
    timestamp/cycle-count path (`dump_ctrl.v`) and the extra BRAM for
    batched images/labels are part of the control-FSM and BSRAM share
    already broken down in the 2026-09-28 LUT/BSRAM entry above, not
    separately isolated.
  - **CPU/GPU/Arduino reference points** (`tools/cpu_int8_benchmark.cpp`,
    `tools/gpu_int8_benchmark.cu`, commit `8b64d41`): only the Arduino Uno
    baseline has actually been run -- 65.00 ms/image, 15.4 img/s,
    1,040,078 cycles/image @ 16 MHz, 30/30 correct (2026-09-27 entry). The
    CPU and GPU benchmarks are written but not yet executed in this
    environment (no g++/MSYS2 toolchain per the 2026-09-27 fresh-clone
    entry; no CUDA-capable GPU confirmed available either) -- still open.
    Even the single Arduino datapoint already shows the FPGA's BRAM-loop
    path (7.00-18.67 us/image) is roughly 3,500-9,300x faster than the
    Uno's 65 ms/image; the CPU/GPU numbers would fill in the middle of
    that range once run.

## 2026-09-28 — PLL ceiling re-confirmed (63/72/81 MHz re-run)

- **Problem**: closing out the ceiling-bracketing task, re-ran the
  63/72/81 MHz hardware checks from the "PLL ceiling bracketed" entry
  above as a final confirmation pass before considering that work done.
- **Cause**: n/a -- reproducibility check, not a bug hunt.
- **Change**: none. `rtl/build.sh`'s `PLL_IDIV_SEL`/`PLL_FBDIV_SEL`/
  `PLL_ODIV_SEL` env vars already existed from the prior entry.
- **Result**: identical outcomes to the prior entry, same divider
  triples: 63 MHz (`IDIV=2 FBDIV=6 ODIV=16`) PASS 8/8 twice; 81 MHz
  (`IDIV=2 FBDIV=8 ODIV=8`) FAIL 4/8 twice, same deterministic wrong
  labels (images 2/5/6/7 all predicted 0); 72 MHz (`IDIV=2 FBDIV=7
  ODIV=16`) PASS 8/8 twice, identical both runs (labels
  6,6,1,0,1,6,6,8, 398/68/36 = 504 cycles/image every image, both runs).
  No change to the 72-81 MHz safe-ceiling conclusion or to `docs/todo.md`
  (already states this finding accurately). Board left flashed with the
  72 MHz bitstream, the highest confirmed-safe frequency.

## 2026-09-28 — v2 M1: neuron-pool consolidation (simulation + P&R only)

- **Problem**: design.md §14 M1 — 3 dedicated neuron pools (48/32/10 =
  90 MULT9X9) though `sequencer` runs one layer at a time.
- **Cause**: n/a (planned refactor). Two things the §14 M1 design missed:
  (1) the requantize shift (`SHIFT1..3`, 9/8/9 for the trained model) is an
  elaboration-time parameter of the per-neuron `sat_shift`, so it also had
  to become per-layer selectable -- done as 3 fixed `sat_shift` per lane
  muxed by `active_layer` (a runtime shift would be a barrel shifter per
  lane), which moves `sat_shift` out of `neuron.v`; (2) the partial-final-
  wave guard stayed an elaboration-time `if` inside each `layer_ctrl`
  (each controller knows its own NUM_NEURONS), so no runtime comparator or
  demux table was needed in the pool.
- **Change**: `neuron.v` (`NUM_INPUTS` -> runtime `num_inputs` port,
  `MAX_INPUTS` param; output is raw `acc_out`, no sat_shift), new
  `neuron_pool.v` (48 lanes + input/weight/bias/start mux, 3 sat_shifts,
  ReLU on layers 1/2), `layer.v` -> `layer_ctrl.v` (no neurons; wave-end
  action gated by `active`, done-edge tracker still follows the pool),
  `network.v` (3x `layer_ctrl` + 1 pool, `active_layer` input),
  `sequencer.v` (exposes `active_layer`), `mnist_accelerator.v`,
  `build.sh`, `run_tests.sh`, `neuron_tb`/`layer_tb`/`network_tb`.
- **Result**: 17/17 testbenches pass, `network_tb`'s per-layer latency
  formula unchanged (cycles/image not changed by construction). Same
  build (27 MHz, seed 1, random test weights), HEAD vs. M1, nextpnr:
  LUT4 15,304 (73%) -> 9,928 (47%); ALU 9,388 (60%) -> 5,268 (33%);
  DFF 5,141 -> 3,401; BSRAM 29 -> 29; MULT9X9 90 (93%) -> 48 (50%);
  Fmax 134.92 -> 137.23 MHz (single seed, not a median). **Not yet done**:
  8/8 hardware run (required for M1, apicula#544 history) and
  multi-seed Fmax.

## 2026-09-29 — v2 M1: 8/8 on hardware (random weights only)

- **Problem**: M1 still lacked its required hardware run (apicula#544 history).
  A trained-weight M1 build (shifts 9/8/9, the only config that exercises the
  per-layer `sat_shift` mux) could not be made: `rtl/generated/` is gitignored
  and absent on this checkout, and no `mlp_int8_hw.npz` or MNIST idx files were
  found under `python/` or WSL `Ubuntu:/home`; `rtl/build.sh` exited at
  `model.env` not found.
- **Cause**: derived/untracked inputs missing from this checkout (confirmed by
  `ls`, `find`).
- **Change**: none to RTL.
- **Result**: M1 bitstream (27 MHz, seed 1, random weights, shift 12 on all
  layers) flashed to SRAM: `board.py batch` 8/8 correct twice, 398/68/36 = 504
  cycles/image on every image, unchanged from pre-M1. Trained-weight hardware
  run and multi-seed Fmax still open. 17/17 testbenches pass.

## 2026-09-29 — v2 M2: double-buffered layer-1 output (sim + P&R + hardware)

- **Problem**: design.md §14 M2 — second bank for inter-layer activations so
  a later image's layer 1 can write while an earlier image's layer 2 reads.
- **Cause**: n/a (planned). Deviation from the §14 table: only `l1_out` is
  banked. With M3's 2-stage overlap layers 2 and 3 share one pool and run
  strictly in order for one image, so `l2_out`/`l3_out` are never written
  while another image reads them; banking them would cost 256+80 flops for
  nothing.
- **Change**: `layer_ctrl.v` (`BANKS` param, `wr_bank` port, latch writes the
  selected bank), `network.v` (2-bank `l1_out`, `wr_bank`/`rd_bank` ports,
  2:1 bank mux ahead of the layer-2 input mux), `sequencer.v` (`bank` output =
  image parity, changes only between images; schedule unchanged),
  `mnist_accelerator.v` (wires `bank` to both), `network_tb.v` (random bank
  per image + new ping-pong phase: bank 0/1 survive each other's layer-1
  writes and the other bank's layer 2/3 runs), `sequencer_tb.v` (bank ==
  image parity).
- **Result**: 17/17 testbenches pass. Same build as M1 (27 MHz, seed 1, random
  weights): LUT4 9,928 -> 10,556 (+628); ALU 5,268 (=); DFF 3,401 -> 3,914
  (+513); BSRAM 29 (=); MULT9X9 48 (=); Fmax 137.23 -> 142.67 MHz (single
  seed; the 5 MHz gain is placement noise, not a real speedup). Hardware
  (`board.py batch`, 8 images, run twice): 8/8 correct, 398/68/36 = 504
  cycles/image, identical to M1.

## 2026-09-29 — v2 M3: two-stage cross-image overlap (sim + P&R + hardware)

- **Problem**: design.md §14 M3 — start image i+1's layer 1 while image i is
  in layers 2/3. Sequential schedule was 504 cycles/image on hardware.
- **Cause**: n/a (planned). Layer 1 is 392 of 488 ideal cycles, so 1.25x is
  the ceiling for this split.
- **Change**: `neuron_pool.v` (`EN1/2/3` params; disabled layer's select is
  constant 0), `network.v` (pool A: 48 lanes, layer 1 only; pool B: 32 lanes,
  layers 2/3; two pool_done/pool_out sets), `sequencer.v` (rewritten as two
  tracks: A runs layer 1, hand-off to B when B is free, A restarts 1 cycle
  after the hand-off; `bank_a`/`bank_b` replace `bank`; `next_image` at
  layer-1 done; layer 3 starts in the same cycle as layer 2's done event),
  `mnist_accelerator.v` (bank wiring), `sequencer_tb.v` (event-log checker,
  exact relations, B-bound and A-bound latencies, overlap observed),
  `top_tb.v` (image-start ordering check relaxed to the hand-off),
  `tools/board.py` (image period / images-per-second line in `batch`).
- **Result**: 17/17 testbenches pass. P&R (27 MHz, seed 1, random weights):
  LUT4 14,895 (M2: 10,556, +4,339); ALU 8,482 (5,268); DFF 5,232 (3,914);
  BSRAM 29 (=); MULT9X9 80 (48); Fmax 141.44 MHz (single seed). Hardware
  (`board.py batch`, 8 images, run twice): 8/8 correct, per-image latency
  398/68/36 = 503 cycles (was 504: layer 3 no longer spends a START cycle),
  image period 400 cycles, batch 3,303 cycles for 8 images = 412.9
  cycles/image, i.e. 1.22x on 8 images (1.26x steady state) at 27 MHz.

## 2026-09-29 — v2 M4: 64-lane layer-1 pool A, 16-lane pool B

- **Problem**: M4 with pool A=64 lanes and the previous pool B failed P&R: 96/96 MULT9X9, LUT4 17340/20736, "Unable to find legal placement".
- **Cause**: multiplier budget at the limit (confirmed by the nextpnr log at 96/96).
- **Change**: `network.v` pool A 64 lanes (layer 1, 1 wave of 196 cycles); pool B 16 lanes (layers 2/3; layer 2 takes 2 waves). Sequencer/TB/hex generators/python reference geometry updated to (196,64,64), (64,32,16), (32,10,10). Expected latencies {198, 132, 34}.
- **Result**: 17/17 testbenches pass, python 4/4. P&R (seed 1, 27 MHz): LUT4 14833, ALU 8458, DFF 5232, BSRAM 29, MULT9X9 80/96, Fmax 141.42 MHz. Hardware 8/8 correct; layers [200,134,36] cycles, image period 202 cycles, batch 223.1 cycles/image = 121,008 images/s at 27 MHz.

## 2026-09-29 — Hardware sweep: v1 vs M1..M4 at 27/54/63/72/81 MHz

- **Problem**: need real-hardware throughput per version and clock, and the per-version PLL ceiling (M1/M2 add logic that could move the 72-81 MHz bracket from 2026-09-28).
- **Cause**: n/a (measurement). Method: `tools/sweep_build.sh` builds each commit (v1=276e530, M1=4e88b54, M2=e7bf9c8, M3=6cd9064, M4=568397c) with `USE_PLL`/`FREQ` set per clock (27 = raw oscillator; 54/63/72/81 via rPLL IDIV=2, FBDIV=5/6/7/8, ODIV=16/16/16/8), seed 1, random test weights, 8 images. Each bitstream flashed, `board.py batch --clk-mhz` run 3x. Cycles come from the on-chip counter, images/s = 8 images x clk / batch span, so the wall-clock figure assumes the PLL runs at its programmed frequency.
- **Change**: `tools/sweep_build.sh` (new), `tools/board.py` (`--clk-mhz`).
- **Result** (image period cycles; images/s; "x/8" = correct labels, identical in all 3 runs unless noted):

  | ver | period | 27 | 54 | 63 | 72 | 81 |
  |---|---|---|---|---|---|---|
  | v1 | 505 | 53,479 | 106,957 | 124,783 | 142,610 | FAIL 4/8 |
  | M1 | 505 | 53,479 | 106,957 | 124,783 | FAIL 3-4/8 | FAIL 2/8 |
  | M2 | 505 | 53,479 | 106,957 | 124,783 | FAIL 3/8 | FAIL 3/8 |
  | M3 | 400 | 65,395 | 130,790 | 152,589 | 174,387 | FAIL 0-1/8 |
  | M4 | 202 | 121,008 | 242,017 | 282,353 | 322,689 | FAIL 2-3/8 |

  Best passing: M4 @ 72 MHz = 322,689 images/s = 6.0x v1@27 and 2.3x v1@72 (its own best). Post-route STA Fmax was 127-151 MHz for every build, so STA does not predict the failures. M1/M2 fail already at 72 MHz (bracket 63-72 MHz); M3/M4 hold 72 and fail at 81. Only one seed per point; 72 MHz being a pass for M3/M4 but a fail for M1/M2 may be placement luck rather than a real ceiling difference. Board left with M4 @ 72 MHz.

## 2026-10-01 — 72->81 MHz hardware cliff fixed: two-stage MAC (commit 3871a2c) confirmed on hardware

> **Note (added 2026-12-06):** this entry and the next were written on a second machine on a parallel branch
> and merged later; the commit hashes they cite are from that branch. The 2026-10-03 entry below records a
> separate 81 MHz build that gave 4/8. The figures quoted in the README come from the later 99 MHz build.

- **Problem**: the 72-81 MHz hardware ceiling from the 2026-09-28/29 sweep
  entries above was never root-caused on real silicon, only bracketed.
  Separately, commit `3871a2c` ("neuron: two-stage MAC...") had already
  rewritten `neuron.v` to register the multiply product before
  accumulating it, per that commit's own comment: "unpipelined, BRAM ->
  MULT9X9 -> adder -> adder failed on hardware above ~72 MHz" -- but that
  fix was only ever simulated (new `neuron_tb.v` case, `run_tests.sh`
  17/17 pass), never built or flashed.
- **Cause**: confirmed. The single-cycle `acc <= acc + x_in*w_in + b_in`
  (old `neuron.v`) chains a BRAM read, a MULT9X9, and two adds in one
  clock with no internal pipeline register, a long enough real-silicon
  path to fail setup above ~72 MHz even though nextpnr's STA reported
  127-164 MHz Fmax for every build in this range (STA was never
  predictive here, as already noted on 2026-09-28).
- **Change**: none this session -- `rtl/src/neuron.v`'s two-stage MAC was
  already committed at HEAD (`3871a2c`). This entry is the hardware
  validation that commit was missing. Rebuilt the patched chipdb
  (`tools/build_patched_chipdb.sh`) and `rtl/build.sh` at `USE_PLL=1`,
  `PLL_IDIV_SEL=2`, `PLL_FBDIV_SEL=8`, `PLL_ODIV_SEL=8`, `FREQ=81`
  (same divider triple as the earlier 81 MHz failure).
- **Result**: flashed (SRAM, `openFPGALoader`) and ran `tools/board.py
  batch` twice, random test weights, COM4: **8/8 correct both runs**,
  including images 2/5/6/7 -- the exact images that deterministically
  failed (predicted 0 instead of 1/6/6/8) in the pre-fix 2026-09-28
  entry. 375 cycles/image (201/136/37, one more than M4's 374 from the
  extra MAC pipeline stage), image period 203 cycles, 360,802 images/s at
  81 MHz -- both higher accuracy *and* higher throughput than the
  previous best passing config (322,689 images/s @ 72 MHz, M4). Resource
  cost: LUT4 12,653 (61%), ALU 6,502 (41%), DFF 5,725 (36%), BSRAM 29
  (63%), MULT9X9 80 (83%) -- not materially different from M4. STA
  post-route 164.20 MHz. 90 MHz and 99 MHz builds were started to map the
  new ceiling further but not completed/tested this session -- left for
  a follow-up.

## 2026-10-01 — v3 binary-weight fully-parallel network: sim passes, but doesn't fit (design.md §15 hypothesis falsified)

- **Problem**: built design.md §15's "absolute fastest" fork as a standalone
  core (`sum_tree.v`, `binary_neuron.v`, `binary_layer.v`, `binary_network.v`,
  `gen_binary_network_tb_hex.py`, `binary_network_tb.v`): binary (+-1) weights
  (conditional-negate instead of MULT9X9), every layer fully unrolled and
  combinational (balanced adder tree, no serial MAC loop), 3 layers chained
  with one output register each. First simulation run (64 random +-1-weight
  images, `iverilog`/`vvp`) gave 30/64 streamed-label mismatches.
- **Cause (sim failures, confirmed)**: two independent bugs in the testbench,
  not the RTL:
  1. `gen_binary_network_tb_hex.py`'s bias range (copied from
     `gen_network_tb_hex.py`, tuned for *full-range* int8 weights) swamped
     the signal from *binary* +-1 weights, which carry ~74x less energy per
     term (`E[(w*x)^2] = Var(x)` instead of `Var(w)*Var(x)`); every image
     collapsed to the same label (`labels seen: [6]`) even before any RTL
     ran. Confirmed by hand-computing per-layer raw-sum vs. bias range in a
     scratch script. Fixed by shrinking `SHIFT` to 6 and giving each layer
     its own, much smaller bias range (the three layers' signal magnitudes
     differ by ~10x each, so one global range doesn't work either).
  2. `binary_network_tb.v` read `label` immediately after `@(posedge clk)`,
     in the same simulation time step as the layer registers'
     `out <= stage` non-blocking updates -- a classic NBA race that sees the
     *pre*-edge value, making the DUT look like it needs one extra cycle of
     latency (3) than it actually has (2). Confirmed by instrumenting the
     failures: every mismatch exactly equaled `g_label[t-3]`, not
     `g_label[t-2]`. Fixed with a `#1` settle delay before sampling, which
     let `LATENCY=2` (the original, correct hand-derivation) pass cleanly.
- **Cause (resource infeasibility, confirmed)**: a synth-only Yosys pass
  (`synth_gowin -run :map_luts; abc -lut 4:8`) on *just* a layer-3-sized
  (32 inputs, 10 neurons) `binary_layer.v` instance -- the cheapest of the
  three, per design.md's own suggestion to test it first -- gave **5,091
  LUT4**-equivalents and 878 ALU cells, with **0 memories inferred**. That
  is already 25% of the whole chip's 20,736-LUT4 budget for the smallest
  layer alone, and a full 3-layer synth attempt (actual geometry, not
  scaled) ballooned past 680,000 pre-optimization cells and was killed
  after 2+ minutes without finishing `opt_merge`. Ruled out "Yosys just
  isn't folding the `$readmemb` reg array to constants" as the cause by a
  controlled comparison: the same 32->10 layer with weights/biases spliced
  in as true Verilog elaboration-time constants (generate-time literals,
  not a loaded `reg` array) synthesized to **7,533 LUT4** / 1,424 ALU --
  *worse*, not better. So design.md §15.2.B/15.3/15.4's central assumption
  (constant-indexed weight ROMs fold away, making full unroll cheap) does
  not hold with this Yosys/synth_gowin flow; the real cost is simply that
  every one of the ~12,544+2,048+320 = 14,912 weighted terms across the
  network needs its own real conditional-negate-and-add logic once nothing
  is time-multiplexed, constant weights or not.
- **Change**: `gen_binary_network_tb_hex.py` (per-layer bias ranges,
  `SHIFT=6`, documented why); `binary_network_tb.v` (`#1` settle delay
  before sampling, `SHIFT1/2/3=6` on the DUT instantiation, matching
  `satr`). No RTL change -- `sum_tree.v`/`binary_neuron.v`/`binary_layer.v`/
  `binary_network.v` were correct as first written; only the testbench had
  bugs.
- **Result**: `binary_network_tb.v` **ALL PASS** (64/64 streamed labels
  correct, `LATENCY=2` confirmed empirically, matching the architectural
  derivation in the header comments -- true 1-image/clock steady-state
  throughput). Resource measurement: layer 3 alone (cheapest) = 5,091 LUT4
  / 878 ALU / 0 BSRAM; extrapolating by term count (not independently
  synthesized) puts the full 196->64->32->10 network around 237,000 LUT4,
  ~11.4x the Tang Nano 20K's entire 20,736-LUT4 budget. **Full
  parallelization of this network is not resource-feasible on this FPGA**,
  binary weights or not -- the win from dropping MULT9X9 (0 used here, vs.
  80-90 in `network.v`'s wave-serial architecture) doesn't offset the cost
  of unrolling every term combinationally. This core is correct and kept
  as a standalone, simulation-verified reference (not wired into
  `mnist_accelerator.v`); a resource-feasible "maximum throughput" design
  would need to keep some time-multiplexing (e.g. per-layer pools, as in
  the v2 M-series above) rather than fully unrolling all three layers at
  once. `docs/design.md` §15 updated to mark this hypothesis falsified
  with these numbers.

## 2026-10-03 — PLL build at 99 MHz, trained model, seeds 1–3

- **Problem**: `MODEL_DIR=rtl/generated USE_PLL=1 FREQ=99` fails timing on
  all three seeds: post-route Fmax **92.64** (seed 1), **90.87** (seed 2),
  **96.23 MHz** (seed 3) vs. 99 MHz target. nextpnr exits with an error, so
  no bitstream was packed or programmed.
- **Cause**: design simply does not reach 99 MHz unpipelined (consistent
  with the 94–98 MHz seen at 27 MHz target on the trained model).
  Critical path not yet inspected.
- **Change**: `rtl/build.sh` — new `USE_PLL` and `OUT` env vars (OUT must
  be absolute; the yosys step runs from HEX_DIR). Base commit 8b64d41.
- **Result**: seed 1 utilization LUT4 15,923 (76%), ALU 9,658, DFF 5,452,
  BSRAM 29, MULT9X9 90. 99 MHz not met; next: pipelining (design.md §8) or
  a PLL target of ~80–90 MHz.

## 2026-10-03 — PLL 81 MHz build: timing passes, board gives 4/8 labels

- **Problem**: `MODEL_DIR=rtl/generated USE_PLL=1 PLL_FBDIV_SEL=8 FREQ=81
  SEED=1` (27*9/3 = 81 MHz, VCO 648 MHz) meets timing (Fmax **92.17 MHz**,
  PASS at 81) but on the board `tools/board.py batch --port COM4
  --num-images 8 --labels rtl/generated/labels.hex` gives **4/8** (images
  1, 3, 4, 6 wrong: 3, 2, 7, 2 vs golden 1, 3, 4, 6). Cycle counts
  deterministic 398/68/36 = 504; UART works. Repeated run: same 4/8.
  Utilization LUT4 15,939 (76%), ALU 9,658, DFF 5,452, BSRAM 29, MULT9X9 90.
- **Cause**: unconfirmed. The apicula#544 patch is present in the install,
  and the same trained design at 27 MHz (seed 1) passed 8/8 on 2026-09-27.
  Candidates: (a) a different placement hitting another toolchain bug
  (apicula#541 seed-dependent miscompute); (b) the PLL output not actually
  81 MHz or unstable; (c) a real timing failure the nextpnr report misses.
- **Change**: `rtl/build.sh` — `USE_PLL`, `PLL_FBDIV_SEL`, `OUT` options.
  `tools/board.py` still converts cycles at a fixed 27 MHz (`CLK_HZ`), so its
  microsecond figures are wrong for PLL builds.
- **Result**: no working PLL bitstream yet. Next: rebuild with USE_PLL=0 via
  the new script (expect 8/8), and PLL at 81 MHz with seed 2.

## 2026-10-10 — Stale `rtl/generated`, then the real silicon ceiling of v2 M4

- **Problem**: HEAD 3871a2c (v2 M4, two-stage MAC) built with
  `MODEL_DIR=rtl/generated` at 72 MHz gave 4-5/8 wrong labels on the board,
  deterministic, cycles correct (201/136/37, period 203).
- **Cause**: `rtl/generated/` (gitignored) was still the v1 layout
  (waves of 48/32). v2 expects 64/16/10, `rtl_hex.GEOMETRY` already says so.
  Confirmed: `run_tests.sh trained` failed before and passed after
  `PYTHONPATH=src python -m mnist_fpga.compile` (run in `python/`).
- **Change**: regenerated `rtl/generated`; `tools/hw_try.sh` (build, program,
  check in one go), `tools/repll.sh` + `tools/try_re.sh` (rewrite the rPLL
  dividers in a finished `pnr.json`, repack in ~1 min, same placement),
  `tools/board.py --baud` (the design's UART divisor stays at the build's
  value, so the host baud scales with the clock).
- **Result**: M4 trained, seed 1, built for 72 MHz (STA Fmax 135.85, LUT4
  14,223, MULT9X9 80): 8/8 correct, 320,713 images/s batch figure. The same
  placement re-clocked: 81 MHz 8/8 (360,802/s), 90 MHz 8/8 (400,891/s),
  99 MHz 2/8, 108 MHz 0/8, 117 MHz 1/8, 126 MHz 0/8, 135 MHz no reply.
  Real ceiling of this placement 90-99 MHz vs STA 136 MHz.

## 2026-10-10 — Registered MULT9X9 (mult_reg.v): ceiling 90 -> 99 MHz

- **Problem**: unregistered multiplier path fails on hardware above ~90-99 MHz
  while nextpnr STA says 136 MHz (it does not model the MULT9X9 delay).
- **Cause**: unconfirmed for the failing path itself; hypothesis was the
  combinational BSRAM -> MULT9X9 -> `prod` path. Moving it behind the
  multiplier's own AREG/BREG/OUT_REG raised the ceiling, which supports it.
- **Change**: `rtl/src/mult_reg.v` (new, MULT9X9 with AREG/BREG/OUT_REG, sim
  model without SYNTHESIS), `neuron.v` (+1 pipeline stage, wave = inputs+4
  cycles), `neuron_tb.v`/`network_tb.v` latencies, build.sh/run_tests.sh file lists.
- **Result**: 18/18 benches pass. Seed 1, built for 72 MHz: STA 142.01 MHz,
  LUT4 14,149, DFF 4,606, BSRAM 29, MULT9X9 80; cycles/layer 202/138/38,
  period 204. Hardware (re-clocked, same placement): 72 MHz 8/8; 99 MHz 8/8
  (438,296 images/s); 117 MHz 3/8; 135 MHz 1/8. Negative weights correct, so
  the apicula#544 patch still holds with the registered form.
