# Roadmap: clock frequency toward the board maximum

Status 2026-10-03. Target board: Tang Nano 20K (GW2AR-18, C8/I7). Companion to
`design.md` §8 (ceilings) and `build_log.md` (measurements).

## Where we are and where the limit is

| | Clock |
|---|---|
| Board crystal | 27 MHz |
| Measured, trained model, unpipelined | 91–96 MHz post-route (99 MHz target fails on seeds 1–3; 90 MHz seed 1: 88.36 MHz) |
| Datasheet hard limit (`MULT9X9`, 9×9, with internal registers on) | **275 MHz** |
| Realistic goal | 180–220 MHz (unverified; see "Expected outcome") |

275 MHz is a ceiling, not a target. Past ~200 MHz the limit is routing delay
across a chip that is 76% LUT / 93% multiplier full, not logic depth.

## Ground rules

- **One change per step, measured.** After each step run the three-seed build
  at a target just above the previous Fmax, record post-route Fmax and the
  critical path (`report.json`), and append a `build_log.md` entry (CLAUDE.md).
- **Rerun simulation after every RTL change** (`rtl/sim/run_tests.sh`, plus the
  `trained` variant). Cycle counts will change (504 now); testbenches that pin
  them need updating deliberately, not silently.
- **Check on the board at each tier**, at least the UART round trip and the
  8 reference labels. Simulation passed while the MULT9X9 bug was wrong on
  hardware (build_log 2026-09-27).
- **Fix the tooling first** (step 0), or the iteration loop is too slow to use.

## Step 0 — Make iteration fast and repeatable

Place-and-route takes ~17 min per seed, and a run was just killed for memory.

- Build seeds one at a time, never in parallel; close other heavy programs.
- Add a `rtl/build.sh` mode (or a `tools/` script) that prints the top critical
  path from `report.json` so every step starts from the actual limiter.
- Parameterise the PLL in `build.sh` so `FREQ`, `PLL_FBDIV_SEL`, `PLL_IDIV_SEL`
  and `PLL_ODIV_SEL` stay consistent (a helper that computes them from a
  requested MHz and rejects values outside VCO 500–1250 MHz / PFD 3–500 MHz).
  Only some frequencies are reachable from 27 MHz.
- Commit the existing `build.sh` options (`USE_PLL`, `OUT`, `PLL_FBDIV_SEL`).

## Step 1 — Get a working PLL bitstream (≈85–95 MHz)

Goal: prove the PLL, `CLKS_PER_BIT` and `DEBOUNCE_CYCLES` on hardware before
any pipelining, so later failures can't be blamed on the clock.

- Pick a PLL target the unpipelined design meets (e.g. 81 MHz,
  `PLL_FBDIV_SEL=8`, or 90 MHz with a passing seed).
- Program it; verify UART works (that proves the derived baud divisor) and the
  8 labels match.
- Check the rPLL parameter formula against Gowin UG286 (open item in `todo.md`).
- Result to log: bitstream Fmax, UART round trip, ns per image (504 cycles).

## Step 2 — Remove the known long paths in the datapath (target ~120–150 MHz)

These are the places where unpipelined logic chains are longest. Do them one at
a time, cheapest first. Each one adds at most a cycle or two per wave.

1. **Split the two adders in `neuron.v`.** Today
   `acc_n = acc + x_in*w_in` feeds `acc_b <= acc_n + b_in` in the same cycle:
   multiplier → 24-bit add → second 24-bit add. Register the product first
   (`prod <= x_in*w_in`), accumulate from `prod`, and add the bias in a
   separate cycle after the last product. Costs one cycle of latency per wave
   (`+1` on `done`).
2. **Register the layer address path in `layer.v`.** `w_rd_addr = w_base +
   in_idx_next` sits behind a 3-way mux and an incrementer and feeds the BSRAM
   address pins directly. Keep a registered `w_addr` that advances by one each
   cycle instead of recomputing `w_base + in_idx_next`; resync it on wave
   change. The same applies to `x_addr = in_idx_next`.
3. **Register the layer 2/3 input mux.** The build log (2026-09-25) found the
   critical path at `in_idx` → `+1` → `x_addr2` → 64:1 mux over `l1_out` →
   `x_in2` (7.65 ns, about half routing). Make the mux read from a registered
   index and register its output (`x_in` must already have one-cycle latency per
   the `layer.v` contract, so this fits the existing interface).
4. **Register `dump_ctrl`'s byte select** (`stage*REC_W + byte_cnt*8`, 7.41 ns
   critical path in the 2026-09-26 entry). This is off the inference path, so a
   multi-cycle or pipelined select costs nothing in throughput.
5. **Register the `sat_shift`/`relu` output** before latching into
   `layer_out`; today it is combinational from `acc_b`.

Exit criterion: three seeds pass at a target ≥ 120 MHz and the critical path
has moved to something other than the items above.

## Step 3 — Use the multiplier's internal registers (target ~150–200 MHz)

The 275 MHz rating assumes the `MULT9X9` input/pipeline/output registers are
on. Yosys's Gowin mapping (`dsp_map.v`) never enables them, so this requires
instantiating the primitive directly.

- Instantiate `MULT9X9` in `neuron.v` with `AREG`, `BREG`, `PIPE_REG` and
  `OUT_REG` enabled as needed; keep a behavioural model for simulation behind
  an `ifdef`, and test that both give identical results.
- **Beware the known bug:** apycula's `gowin_pack` computes an unsigned product
  for GW2A `MULT9X9` with unregistered sign inputs (apicula#544, patched by
  `tools/patch_gowin_pack.sh`). Registering the sign inputs may remove the
  trigger, but re-verify on hardware with negative weights; do not assume the
  patch or the registers make it correct.
- Re-sync the accumulate stage and `done` timing to the extra latency.
- With the multiplier registered, the 24-bit accumulate (ALU chain) becomes the
  critical path. See step 4.

## Step 4 — Shorten the accumulator and reduce fanout (target ~200 MHz)

- **Accumulator carry chain:** the 24-bit wrapping accumulate is a ripple
  chain on the ALU primitives. Options: carry-save accumulation (two
  registers, resolve once at the end), or a narrower accumulator if the
  trained weights' real range allows it (check against `quantize.py`'s
  saturation statistics; the width must stay bit-exact with the NumPy
  reference or the 97.17% result changes).
- **`x_in` fanout:** one `x_in` drives 48 neurons. Replicate it into several
  registered copies (e.g. 4 groups of 12) so routing delay doesn't dominate.
- **Weight word fanout:** the 384-bit weight word is split across 48 neurons;
  check the BSRAM output register is on and that placement keeps neurons near
  their slice.
- **BSRAM:** enable the output register on all BSRAM reads (2.26 ns →
  0.31 ns clock-to-out). This should already be in step 2/3; at ~200 MHz it is
  mandatory.
- **Utilisation:** LUT4 at 76% makes routing harder. Cheap reductions (the
  LUT-usage item in `todo.md`: suspect the 90 neurons' 24-bit adders) give
  placement more room.

## Step 5 — Push toward the ceiling (200 → 275 MHz)

Only if step 4 reaches ~200 MHz with margin, and if the extra speed matters
(see "Is it worth it").

- Constrain placement (nextpnr region constraints, or a floorplan) so each
  wave's neurons and the multipliers they use stay local.
- Try many seeds (`SEED=1..N`) and keep the best; Fmax varies by ±5 MHz
  between seeds already.
- Pad pipeline stages everywhere a path is still > 3.6 ns (the 275 MHz period).
- Consider the multiply-add primitive (265 MHz rating, lower than plain
  multiply) only if it removes the separate accumulate chain.
- Expect diminishing returns: the datasheet figure is for the primitive alone.

## Expected outcome

| Step | Plausible Fmax | Per image (cycles ≈ 510–530) |
|---|---|---|
| 1 PLL only | 81–90 MHz | ~6 µs |
| 2 datapath splits | 120–150 MHz | ~3.5–4.5 µs |
| 3 MULT9X9 registers | 150–200 MHz | ~2.6–3.5 µs |
| 4 accumulator + fanout | ~200 MHz | ~2.6 µs |
| 5 floorplan + seeds | 220–250 MHz (best case) | ~2.1–2.4 µs |

These are estimates, not measurements; the numbers in `design.md` §8 ("150–200
MHz, guess") are the only prior. Replace with measured values as steps finish.

## Is it worth it

- Over UART the board is I/O-bound (25.84 ms per image, 19.62 ms of it wire
  time at 115200 baud). A faster clock does not change that.
- The gain is only in the on-chip BRAM-loop benchmark (the `todo.md`
  "Benchmark report" item). That is where ~18.7 µs → ~2–3 µs shows up.
- A higher UART baud rate (the divisor derives from `CLK_HZ`) would improve the
  streamed number far more than any clock work past step 1.

## Risks

- **Toolchain:** the Yosys/nextpnr/apycula flow already needs three workarounds
  (ABC9 crash, BSRAM hold arcs, `MULT9X9` sign bug). Registering the multiplier
  (step 3) is the most likely place for another one.
- **Silent hardware mismatch:** simulation does not model the packing step. Every
  tier needs a real board check.
- **Bit-exactness:** any accumulator narrowing (step 4) must keep the RTL
  identical to `reference.py`, or the quantisation results are invalidated.
- **Build time and memory:** ~17 min per seed and large memory use limit how
  many seeds can be tried per day.
