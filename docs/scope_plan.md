# Oscilloscope plan (MNIST accelerator on the Tang Nano 20K)

Written 2026-11-21 for the first scope session. Everything below the cycle counter is already measured
over UART (`tools/board.py`); the scope adds a measurement that does not depend on the design reporting
its own timing. Items marked **[verify]** are things I could not confirm from sources.

## What we want to know

| # | Question | Why it matters |
|---|---|---|
| Q1 | Do the scope times equal the on-chip cycle counts at the real clock? | Checks the cycle counter and the readback path themselves (design.md, section 12, "oscilloscope confirmation"). |
| Q2 | Why does the board fail at 117 MHz when nextpnr reports 127-151 MHz? | The README says the cause is unconfirmed (the multiplier delay missing from the timing model is only a suspect). |
| Q3 | When it fails, is it the data path (wrong labels, same cycle counts) or the control path (different timing)? | Tells which part limits: multiplier, block RAM, accumulator, or the sequencer. |
| Q4 | Is the throughput number (438,296 img/s) what the hardware really sustains? | It is a batch figure over 8 images (README). The scope shows the steady image period. |

## Signals

The design has no spare header pins in its pin file, so the build option `SCOPE_OUT=1` puts three scope
signals on the unused LED pins (`rtl/src/mnist_accelerator.v`; the default, 0, leaves them off and changes
nothing):

| Pin (FPGA) | Signal | Polarity |
|---|---|---|
| `led[0]` (15) | run in progress (the whole batch) | active low (the LED is on while it runs) |
| `led[3]` (18) | toggles when an image starts layer 1 | the scope sees the inverted level |
| `led[4]` (19) | toggles when an image's last layer finishes | the scope sees the inverted level |
| `led[5]` (20) | system clock / 32 | the scope sees the inverted level |
| `uart_tx_pin` (69) | the UART to the host | idle high |

Toggles, not pulses, because a one-cycle pulse is only 10 ns at 99 MHz. The edges are what matter, so the
inversion does not.

How to probe: the pins also drive the board LEDs through a resistor, which is fine for a scope (the LEDs
glimmer while the signals toggle). Clip the probe on the FPGA side of the LED resistor or on a via of the
same net, and the ground on a GND pad. **[verify]** the exact pad locations on the Tang Nano 20K schematic
before the session; I did not look them up. A 100 MHz scope sees the 3.09 MHz reference and the toggles of
a 2 us image period easily; it is too slow for the 99 MHz clock itself, which is why the clock is divided by 32.

Build and load (from the repository root, Git Bash; the helper scripts pass the environment through):

```
SCOPE_OUT=1 tools/hw_try.sh 99          # build at 99 MHz (seed 1), program, run the batch check
```

`tools/hw_try.sh <MHz> [seed]` builds the trained model at a PLL frequency, programs the board and runs
`tools/board.py batch`; the result is in `build/hw_<MHz>_s<seed>.log`. The PLL gives multiples of 9 MHz
(`9 x (FBDIV + 1)`).

## Step 1: clock (Q1 groundwork)

With the 99 MHz build loaded, measure `led[5]` with the frequency counter: 99 MHz / 32 = 3.094 MHz. The
actual PLL output is 27 MHz x 11 / 3 = 99 MHz (`clk_reset_gen.v`). If the counter disagrees, stop: the
clock is not what the cycle counter assumes, and every later comparison would be wrong.

## Step 2: image period and latency (Q1, Q4)

Send the batch command (`python tools/board.py batch --port COMx --num-images 8 --labels
rtl/generated/labels.hex --clk-mhz 99`; the script prints the cycle numbers). The scope shows the
`led[3]` edges (one per image start) and the `led[4]` edges (one per image result).

- **Image period** = time between two `led[3]` edges. Expected: the `image period cycles` line of
  `board.py` (204 cycles for the current design, README) / 99 MHz = **2.06 us**.
- **Latency of one image** = from a `led[3]` edge to the `led[4]` edge of the same image. Two images are
  in flight (the next image starts layer 1 before the previous one is done), so pair the edges in order
  rather than by adjacency. Expected: the `per-image total cycles` line of `board.py` / 99 MHz.
- **Whole batch** = the width of the `led[0]` pulse (low). Expected: first start to last result, about
  `7 x period + latency`.
- Equal within one cycle (10 ns): the on-chip counter and the throughput claim are confirmed
  independently of the UART. Different: the counter or its readback is wrong, or the sequencer idles
  between images in a way the counter does not see; report the difference, it is a finding.

## Step 3: where does the board stop working (Q2, Q3)

The history: nextpnr reports 127-151 MHz, the board works up to 99 MHz (117 fails; before `mult_reg`, 90 MHz
worked and 99 failed). The scope can say what kind of failure it is.

1. Use `tools/try_re.sh <build_dir> <MHz> <cpb>`: it re-clocks an already routed build (same placement,
   about a minute) and runs the batch check, so one placement can be walked through 99, 108, 117, 126 MHz
   quickly. `tools/hw_try.sh <MHz> <seed>` builds a new placement for a given seed (about 25 minutes);
   try 3-4 seeds at the first failing frequency.
2. At each frequency, with `SCOPE_OUT=1`, record: labels correct (x/8), and the scope readings of step 2.
3. At the first failing frequency decide between the two failure types:

| What the scope shows | What `board.py` shows | Conclusion |
|---|---|---|
| `led[5]` is the programmed frequency; image period and latency equal the cycle counts | some labels wrong | **Data path** fails (multiplier, block RAM read, accumulator, requantisation). The control path is fine. |
| the toggle cadence is irregular or not equal to the cycle counts, or `led[0]` never ends | timeouts or garbage | **Control path** (sequencer, handshakes) fails. |
| `led[5]` is not the programmed frequency | anything | The PLL is not locked or not producing that frequency: a clock problem, not a timing problem. |

4. Seed dependence tells the next question: if the failing frequency changes with the seed (placement),
   the limit is in the routing of general logic; if it is about the same for every seed, a hard primitive
   (the `MULT9X9` multiplier, `BSRAM` output) is the limit. The earlier `mult_reg` result (a register on the
   multiplier raised the working clock from 90 to 99 MHz) already points at the multiplier path.
5. Which wrong labels / which neurons are wrong (the dump gives per-image labels) tells whether the
   errors are spread (accumulator carry chain, widely used) or concentrated (one block RAM or one lane).

## Step 4: UART (sanity, optional)

`uart_tx_pin` shows the 0xA5 dump: bit time must be `CLKS_PER_BIT / f_clk` = 8.68 us at 115,200 baud (the
real baud differs slightly when the build's divisor does not divide the clock: `try_re.sh` prints the
corrected `--baud`). It also confirms the dump length (29 bytes per image, README).

## What this will and will not prove

- It confirms the cycle counter and the throughput independently, and classifies the failure above 99 MHz
  as data path or control path, and as placement-dependent or primitive-dependent. It does not by itself
  say which primitive: that needs a build variant (for example with the accumulator or block RAM output
  registered) and a repeat of step 3.
- Accuracy numbers are not a scope topic: they come from the bit-exact reference model and the 8-image
  hardware check (README, "Known limitations": a longer board test with a checksum is still missing; it
  fits into the same session by running the batch repeatedly).
