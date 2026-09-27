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

- [ ] **PLL / higher clock** (after the first working 27 MHz bitstream):
      RTL done (`USE_PLL=1` on `mnist_accelerator`, default 99 MHz; reset
      held until lock; `CLKS_PER_BIT`/`DEBOUNCE_CYCLES` derived from
      `CLK_HZ`). Left: check the rPLL formula against Gowin UG286, worst
      Fmax over several seeds at `--freq 99`, then on hardware (UART works
      = clock right). Ceilings: `design.md` §8.
- [x] **UART-streamed mode** RTL (milestone 7): `'I'` + 196 bytes →
      stream slot → one image → 29-byte dump (`cmd_ctrl.v`, `image_bram`
      stream slot, `sequencer` single runs, `dump_ctrl` runtime count).
- [ ] **Benchmark report** (§12): BRAM loop vs UART, real Fmax,
      per-image determinism.
- [ ] **LUT usage**: 73% is more than expected; break it down (suspect: the
      90 neurons' 24-bit accumulate/bias adders).
- [ ] **Pipelining** (only if needed, §8): split the layer input mux,
      registered BSRAM output, multiplier internal registers.

## Housekeeping

- [ ] README "Status" says RTL not started; `rtl/README.md` is stale.
- [ ] `neuron.v` header describes ports that don't exist (`x_flat`,
      per-layer ACC widths); `layer.v`/`weight_bram.v` point to the
      gitignored `docs/rtl_guidelines.private.md`.
- [ ] `neuron.v` doesn't saturate on accumulate (design doc §6); 24 bits
      suffice for current sizes, but the compiler should clamp biases.
- [ ] `uart_tb.v` is an empty stub (`uart_rx_tb` covers loopback).
