# To-do

Open work, roughly in order. Milestone numbers refer to `design.md` §11;
measurements and past fixes are in `build_log.md`.

## Next

- [x] **Build infrastructure**: `rtl/tangnano20k.cst` (pins from Sipeed's
      examples) and `rtl/build.sh` (synth → P&R → pack → `prog`/`flash`).
- [x] Run-all-testbenches script: `rtl/sim/run_tests.sh`.
- [x] **Hardware-matched quantization**: `quantize.py` now does symmetric
      per-tensor int8 with one power-of-two shift per layer;
      `mnist_fpga/reference.py` is the bit-exact integer model (checked
      against the RTL golden labels by `python/tests/test_reference.py`).
      fp32 97.14% → INT8 97.17% test accuracy, shifts 9/8/9. `network.v` /
      `mnist_accelerator.v` take `SHIFT1..3` (default 12).
- [x] **Compiler script** (milestone 5): `python -m mnist_fpga.compile`
      (NumPy only) writes `rtl/generated/` (w/b/images/labels/truth `.hex`,
      `model.env`, `manifest.json`); `MODEL_DIR=rtl/generated rtl/build.sh`
      builds it with the trained shifts. `network.v` stays hand-written and
      parameterised (v1 fixed architecture, design.md §7).
- [x] **Full-network sim with trained weights** (milestone 6): `top_tb
      -DTRAINED`, all real images + negative test pass (commit `b34d43c`).
- [x] **First run on the board at 27 MHz**: ran both weight sets
      (trained, `rtl/generated/`; random test, `rtl/sim/`) via `batch` and
      `stream` on COM4 — both initially gave ~87.5% wrong, deterministic,
      seed-independent labels. Root cause: apicula#544 (GW2A `MULT9X9`
      computes an unsigned product when sign inputs aren't registered,
      which is what `neuron.v`'s combinational per-cycle MAC does).
      **Required**: run `tools/patch_gowin_pack.sh` once per OSS CAD Suite
      install before building for real hardware -- simulation doesn't
      exercise the buggy path, so it can't catch this. With the patch,
      both weight sets pass 8/8 on hardware, batch and stream, matching
      simulation exactly (docs/build_log.md, 2026-09-27).
- [ ] Re-check `tools/patch_gowin_pack.sh` after any apycula upgrade (it
      errors loudly instead of silently no-op'ing if the surrounding code
      no longer matches, but the fix should also be proposed upstream to
      apicula so this stops being a local patch).

## Later

- [x] **PLL / higher clock**: RTL done (`USE_PLL=1` on `mnist_accelerator`,
      `PLL_IDIV_SEL`/`PLL_FBDIV_SEL`/`PLL_ODIV_SEL` parameters, also now
      exposed as `rtl/build.sh` env vars of the same names; reset held
      until lock; `CLKS_PER_BIT`/`DEBOUNCE_CYCLES` derived from `CLK_HZ`).
      nextpnr STA passes with large margin (116-142 MHz) at every
      frequency tried, but is **not predictive of the real ceiling**
      (`build_log.md` 2026-09-27/28): 99 MHz fails non-reproducibly, 81
      MHz fails deterministically (same wrong labels every run), 72 and
      63 MHz both pass 8/8 twice. **Real safe ceiling on this board
      sample: between 72 MHz (confirmed safe) and 81 MHz (confirmed
      unsafe).** Board currently flashed with the 72 MHz bitstream
      (`PLL_IDIV_SEL=2 PLL_FBDIV_SEL=7 PLL_ODIV_SEL=16`). Ceilings:
      `design.md` §8. Left open if more margin is ever needed: narrow the
      72-81 MHz bracket further, get a real timing report for the failing
      path, or check ceiling variance across temperature/board samples.
- [x] **UART-streamed mode** RTL (milestone 7): `'I'` + 196 bytes →
      stream slot → one image → 29-byte dump (`cmd_ctrl.v`, `image_bram`
      stream slot, `sequencer` single runs, `dump_ctrl` runtime count).
- [x] **Benchmark report** (§12): BRAM loop vs UART, real Fmax,
      per-image determinism (`build_log.md`, 2026-09-28). BRAM-loop
      7.00 us/image at 72 MHz (142,857 img/s) vs. UART-streamed 25.84 ms
      round trip at 27 MHz (~1,384x slower, dominated by wire time);
      cycle count (504) deterministic across every hardware run logged
      to date. Left open: 72 MHz UART figures assumed not remeasured,
      whole-batch gap-free assumption unconfirmed, CPU/GPU reference
      benchmarks written but not yet run (no g++/CUDA toolchain here).
- [x] **LUT usage**: broken down (`build_log.md`, 2026-09-28). ALU (60%
      of its own separate budget) is dominated by the neuron adders as
      suspected (5,740/9,396 ALU cells, 61%, are inside `neuron_inst`);
      the 73% LUT4 figure is a distinct resource category from ALU on
      this device and isn't explained by them -- it's spread across
      per-neuron `sat_shift`, layer/network addressing and muxing
      (including the Fmax-critical inter-layer mux, design.md §14), and
      control FSMs, with no single dominant source.
- [ ] **Pipelining** (only if needed, §8): split the layer input mux,
      registered BSRAM output, multiplier internal registers.

## Housekeeping

- [x] README "Status" says RTL not started; `rtl/README.md` is stale.
      (Already fixed, commit `756230a`; this item was itself stale.)
- [x] `neuron.v` header describes ports that don't exist (`x_flat`,
      per-layer ACC widths). (Already fixed, commit `80a498e`.)
      `layer.v`/`weight_bram.v` pointed to the gitignored
      `docs/rtl_guidelines.private.md` -- dropped those references
      (2026-09-28), the surrounding comments already carry the content.
- [x] `neuron.v` doesn't saturate on accumulate (design doc §6): 24 bits
      suffice for current sizes, and the compiler already clamps biases
      and asserts the bound (`quantize.py`'s bias clamp,
      `compile.py`'s `assert ... "bias too large"`) -- no RTL-side
      saturation needed.
- [x] `uart_tb.v` was an empty stub duplicating `uart_rx_tb`'s loopback
      test and `uart_tx_tb`'s framing checks, and wasn't wired into
      `run_tests.sh`; deleted (2026-09-28) instead of filling it in.
