# To-do

Open work, roughly in order. Milestone numbers refer to `design.md` §11;
measurements and past fixes are in `build_log.md`.

## Next

- [ ] **Build infrastructure**: commit a `.cst` pin file (clk27=4,
      rst_n_btn=88, uart_rx_pin=70, uart_tx_pin=69, led[0..5]=15..20,
      verify against the Tang Nano 20K schematic) and a synth → P&R → pack →
      program script (Yosys ABC9 workaround, `--chipdb` from
      `tools/build_patched_chipdb.sh`).
- [x] Run-all-testbenches script: `rtl/sim/run_tests.sh`.
- [ ] **Hardware-matched quantization**: the RTL uses symmetric int8 with
      zero-point 0 and one power-of-two shift per layer; PyTorch `fbgemm`
      PTQ uses quint8 activations with zero-points, per-channel weights and
      float rescaling. Pick a scheme the RTL implements, add a bit-exact
      integer Python reference model, record fp32 vs INT8 accuracy.
      `network.v` must pass `SHIFT_AMOUNT` per layer (all default to 12 now).
- [ ] **Compiler script** (milestone 5): checkpoint → weight/bias/image
      `.hex` in `layer.v`'s word layout (see `rtl/sim/gen_network_tb_hex.py`),
      per-layer shifts, golden labels; generate `network.v` / `rtl/generated/`.
- [ ] **Full-network sim with trained weights** (milestone 6).
- [ ] **First bitstream on the board at 27 MHz**, plus a host-side Python
      serial script: send `R` (batch) and `I` + 196 pixel bytes (streamed,
      29-byte reply), parse the dump (format in `dump_ctrl.v`), compare
      labels with golden, time the streamed round trip on the host. If results differ from simulation, try
      other placement seeds first (apicula#541: seed-dependent signed
      compare errors on GW2A-18C).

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
