# MNIST Inference Accelerator — Design Document

Status: v1 draft.

Target board: Tang Nano 20K (Gowin GW2AR-18C). Exact LUT/BSRAM/DSP counts are not asserted here — confirming them against the real datasheet is the first action item before writing any RTL (see §13). "How many neurons fit" is an open question to be answered empirically with `yosys synth_gowin` + `nextpnr-himbaechel` utilization reports, not assumed in advance.

**Goal:** this project is primarily about understanding the full pipeline from a trained model to a working bitstream — the abstraction layers involved, and the failure modes specific to each one (quantization error, fixed-point overflow, handshake bugs, resource exhaustion) — rather than maximizing accuracy or feature count. Because of that, this doc consistently favors measuring over assuming (§6, §8, §11 step 1, §12), and treats a documented, falsifiable claim as more useful than an impressive-sounding but unverified one.

## 1. Overall pipeline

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

Every stage above has a decision attached to it; those are the rest of this document.

## 2. Network scope: 1-layer / deep MLP / CNN

**Recommendation: small fully-connected MLP first** — 784 raw pixels is likely too many to fan into fabric directly, so a downsampled/simplified input feeds a 2–3 layer MLP with tens of hidden units. CNN support stays an explicit phase-2 item, not v1.

| Option | Pros | Cons |
|---|---|---|
| Single-layer perceptron | Simplest possible full pipeline (train→quantize→compile→RTL→board→verify) end to end | Not much of a "deep learning" story; won't reach strong MNIST accuracy; doesn't exercise layer-to-layer handshaking |
| Small deep MLP (2–3 FC layers) | Exercises the real hard part — layer→network composition, valid/ready propagation, per-layer quantization scale — while addressing stays trivial (flat input vector) | Full 784-pixel input is a lot of MACs per neuron if done naively; needs downsampling or a multi-cycle neuron |
| CNN | The architecturally "correct" choice for MNIST-grade accuracy | Sliding-window addressing, weight reuse across spatial positions, and pooling are each real design problems; combining them with the MLP infrastructure and the toolchain in one pass is more scope than a first working version needs |

Why MLP first: a CNN's incremental cost (im2col-style addressing or true sliding-window MACs, weight sharing, pooling) is orthogonal to everything else here (quantization, the compiler, the handshake protocol, verification) and can be added later as a second layer type once the MLP skeleton is proven end to end.

## 3. Module architecture: parameterized vs. per-size modules

**Recommendation: one parameterized neuron module, instantiated by a parameterized layer module via `generate`, instantiated by a network module** — not separate hand-written modules per layer size.

The neuron module takes `NUM_INPUTS`, `DATA_WIDTH`, and `ACC_WIDTH` as parameters; the layer module takes `NUM_INPUTS` and `NUM_NEURONS` and instantiates `NUM_NEURONS` copies of the neuron in a `generate for` loop; the network module instantiates however many layer instances the compiler script decides, each with its own parameter set, chained together.

Ports use a flattened-bus convention (`input [NUM_INPUTS*DATA_WIDTH-1:0] x_flat`) rather than SystemVerilog unpacked array ports, for portability across the toolchain.

| Approach | Pros | Cons |
|---|---|---|
| Parameterized neuron/layer/network (recommended) | One module to verify instead of N; changing hidden-layer width is a parameter edit, not new RTL; matches how the compiler script works (emit parameter values + weight files, not bespoke code per layer) | Slightly harder to read for someone unfamiliar with `generate`; a bug in the parameterized module is a bug everywhere it's instantiated |
| Hand-written module per layer size | Simple to read in isolation | Doesn't scale — architecture search during training means hand-writing new RTL every time hidden width changes, which defeats the point of having a compiler at all |

Open design question inside "parameterized": does each neuron compute all its MACs in one clock cycle (fully combinational/single-cycle dot product) or iterate one MAC per cycle through a shared multiplier? That's a resource/latency tradeoff with the same module interface either way — decide per-layer once fan-in is known (a 20-input hidden layer is cheap fully parallel; a 784-input input layer probably isn't, hence the downsampling note in §2).

## 4. Loading data onto the FPGA: UART vs BRAM-init vs Ethernet

**Recommendation: weights/biases via `$readmemh`-initialized BRAM at synthesis time for v1 (fixed at build time); UART for feeding test input vectors and reading results back; Ethernet deferred.**

| Mechanism | Pros | Cons |
|---|---|---|
| BRAM `$readmemh` (weights) | Zero runtime loading logic — compiler emits a `.hex` file, Yosys/nextpnr bake it into initial BRAM contents; matches "inference only, no on-device training" | Changing weights means re-synthesizing and reprogramming — no online recalibration this way (§10) |
| UART (test vectors + results) | Simple, well-understood host↔FPGA channel already needed for verification | Slow — fine for correctness testing, not representative of a deployed system's input rate, which isn't the goal here |
| UART (weight reload, for recalibration) | Reuses the interface already needed for test vectors | Still needs on-FPGA logic to write into BRAM at runtime, not just synthesis-time init — real added complexity, scoped separately in §10 |
| Ethernet | Reusable with a separate low-latency project's existing MAC/PHY work | Building an unproven Ethernet path for two projects at once multiplies risk in both; MNIST inference doesn't need Ethernet's throughput anyway |
| BRAM-preloaded test-image batch (10–100 images, synthesis time) | Removes UART from the per-inference critical path — an on-chip sequencer feeds the network back-to-back from BRAM, so measured latency/throughput reflects the accelerator alone. Enables the §12 benchmark | Needs a second `$readmemh` BRAM (separate from weights) and a small sequencer FSM; image count capped by remaining BSRAM capacity — another number to measure, not assume |

The Ethernet angle is worth revisiting once that other project's Ethernet ingest path is proven — reusing a working MAC/PHY block is cheap once it exists; building it twice, unproven, at the same time is not a shortcut.

**Addendum — preloading a test-image batch for benchmarking, not just weights.** The same `$readmemh`-at-synthesis mechanism used for weights extends to preloading a batch of test inputs: 10–100 downsampled images (however many fit once weight-BRAM usage is known), exported by the compiler script (§7) alongside the golden-vector testbench data it already produces (§9) — same source data, two consumers. An on-chip sequencer then walks the batch with no host round-trip in between; see §12 for what this measures and how.

## 5. Training stack, and where each stage of the project runs

**Recommendation: PyTorch, trained under WSL2. Everything downstream of the checkpoint — compiler script, RTL simulation, synthesis/timing sign-off, programming, UART harness — runs natively on Windows, using the OSS CAD Suite installed there.**

PyTorch over TensorFlow: its quantization tooling (`torch.ao.quantization` for PTQ/QAT) and the FPGA-oriented toolchains built on top of it (Brevitas/FINN) are the more directly relevant ecosystem here. `state_dict()` also gives plain, easily-introspectable tensors — exactly what a weights→RTL compiler needs to walk, with no graph-freezing step in the way.

WSL2 for training specifically: CUDA/cuDNN/driver version-pinning is historically the fragile part of ML installs on native Windows, not PyTorch itself. WSL2's CUDA passthrough has been solid for years and gives a standard Linux `pip install` experience, so training + PTQ — the only stages that actually benefit from the GPU — stay there. This barely affects speed either way: a model this small trains in seconds to low minutes even on CPU; the real motivation is avoiding install friction.

Everything else runs on native Windows instead, for two reasons:

1. The RTL toolchain (OSS CAD Suite) is already installed and working there, with no GPU-driver-style fragility to avoid in the first place.
2. USB/UART passthrough is WSL2's known weak point, and the RTL loop is exactly where it would bite — `openFPGALoader` programming and the UART harness both need repeated access to a USB device that resets/re-enumerates during normal use (the board drops and reappears after every flash). Under WSL2 that typically means re-attaching the device through `usbipd-win` on a regular basis, turning the most-repeated step in the workflow into the most fragile one. Running natively avoids that failure mode entirely.

The compiler script (§7) has only a design-time dependency on the RTL — it needs to agree on an interface contract (parameter names, `$readmemh` format, bit widths, per §3), but never invokes Yosys/nextpnr/iverilog itself; it's plain Python file I/O over a `state_dict()`. It runs on Windows for workflow convenience (one environment for the whole edit→sim→synth→program loop), and since it only reads a checkpoint (no training, no GPU), a CPU-only `pip install torch` there is painless — unlike the CUDA install that motivates keeping training itself in WSL2.

The only thing crossing the WSL2/Windows boundary is the trained/quantized checkpoint files (`mlp_fp32.pt`, `mlp_int8.pt`) — small, infrequent, one-directional (`git push`/`pull`, or reading WSL2's filesystem from Windows via `\\wsl$\...`). No USB device ever crosses the boundary.

| | PyTorch | TensorFlow |
|---|---|---|
| Quantization tooling relevant to FPGA export | Brevitas/FINN-style, PyTorch-native | Exists (TFLite quantization) but the FPGA-specific ecosystem is thinner |
| Weight introspection for a custom compiler | `state_dict()`, plain tensors | Keras layer API — workable, extra abstraction layer |

| Stage | Environment | Why |
|---|---|---|
| Train + PTQ | WSL2 | Only stages that benefit from the GPU |
| Compiler script (§7) | Native Windows | Design-time-only RTL dependency; CPU-only torch install is trivial; shares an environment with the tools consuming its output |
| RTL sim (Icarus + GTKWave), synthesis/timing (Yosys + nextpnr-himbaechel), programming (openFPGALoader), UART harness | Native Windows | No USB/UART passthrough exposure; entire edit→sim→synth→program loop stays in one environment |

## 6. Quantization

**Recommendation: post-training quantization (PTQ) to INT8 first, with QAT as a fallback only if PTQ accuracy loss proves unacceptable for a network this small.**

A network this small has enough headroom that calibrated PTQ (INT8 weights/activations, per-layer or per-channel scale from a calibration pass) should land close to the fp32 baseline. QAT adds real engineering cost (fake-quant nodes during training, a more finicky training loop) for a benefit that may not be needed — start with PTQ and only add QAT if measurement shows it's necessary.

Fixed-point convention: Q-format (Qm.n) fixed point throughout; a multiply produces Q(2m).(2n), renormalized with an arithmetic right shift (`>>>`, since values are signed); saturate on accumulation rather than truncate/wrap, to avoid silent overflow corrupting a classification.

*As built (2026-11):* the accumulator in `neuron.v` is a plain wrapping 24-bit register, and saturation happens once, in `sat_shift.v`, when the shifted sum is narrowed to INT8. Overflow of the accumulator is excluded at compile time instead: the compiler asserts the worst case `max|b| + inputs * 127 * 128 < 2^23` for every layer (activations are 0..127 after ReLU, |w| <= 128; layer 1: 3.19 M < 8.39 M), so the 24-bit sum cannot wrap (`mnist_fpga/compile.py`, `ACC_BITS`).

Activation function hardware cost — a real design axis, not a detail:

| Activation | Hardware cost | Notes |
|---|---|---|
| ReLU | Near-free (`max(x,0)`, compare-and-select) | Default for hidden layers |
| Sigmoid / tanh | Needs a LUT-based or piecewise-linear approximation — real area cost and an accuracy-vs-resource tradeoff in the approximation itself | Avoid unless the trained architecture requires it |
| Softmax | Skip entirely at inference time for classification — `argmax(logits) == argmax(softmax(logits))` since softmax is monotonic, so its exponentials/normalization are pure hardware cost for zero decision-changing benefit | Only implement if calibrated probabilities are needed, not just a predicted label |

**Future extension — knowledge distillation:** out of scope here. Distillation shrinks the *architecture* (train a smaller student against a larger teacher's soft labels), which is orthogonal to quantization shrinking bit-width. Not worth it on a model this small and a task this easy; would matter on a future project with a deeper/wider model and a harder dataset, where shrinking the architecture itself — not just its numeric precision — is necessary to fit the target FPGA's resource budget.

## 7. The "Python compiler" idea

**Recommendation: build it, scoped as a v1 fixed-architecture generator** (weights/biases → RTL parameter values + `$readmemh` files for a specified network shape), not a fully generic arbitrary-depth-and-width compiler.

This is the same category of tool as hls4ml/FINN, scoped down to a fixed MLP topology: walk a PyTorch `state_dict()`, quantize each layer's weights to INT8 with a calibrated per-layer scale, and emit both the `generate`-loop parameters and the `.hex` weight-init files the RTL consumes.

Scope discipline matters here specifically because "generic compiler for arbitrary architectures" is an open-ended problem on its own. A v1 that handles "N fully-connected layers, each with a chosen width and activation, all INT8" covers everything this project needs. CNN support in the compiler is the same phase-2 stretch item as CNN support in the RTL itself (§2).

## 8. Pipelining

Terminology first, since it affects the design: minimizing **latency** (time from input-ready to output-ready) and maximizing **throughput** (results per second) are different goals — more pipeline stages generally improve steady-state throughput but increase the latency of the first result. For a single-inference interactive demo, latency is what matters; pipelining only pays off when streaming many inferences back-to-back.

**Recommendation: write the datapath unpipelined first, then pipeline reactively based on what nextpnr's actual critical-path timing report says needs it**, rather than pipelining speculatively. This MLP datapath has no feedback loop (data flows strictly layer to layer), so "measure first, then add registers where the critical path actually is" applies cleanly — no need to plan pipeline depth before writing RTL.

### Clock frequency ceilings (brainstorming, 2026-09-25 — not a decision)

> **HARD LIMIT: 275 MHz.** No version of this accelerator can be clocked
> faster: every neuron uses a hard `MULT9X9`, and Gowin rates those at
> 275 MHz max (GW2AR-18, speed grade C8/I7, [DS226](https://cdn.gowinsemi.com.cn/DS226E.pdf)
> Table 3-16). The PLL's 625 MHz ceiling only matters for designs without
> multipliers.

Datasheet limits (DS226 §3.4, C8/I7, the Tang Nano 20K's grade):

| Block | Limit |
|---|---|
| PLL output | 3.9–625 MHz (VCO 500–1250 MHz, PFD 3–500 MHz) |
| DSP: 9×9 / 18×18 multiply | 275 MHz |
| DSP: 18×18 multiply-add | 265 MHz |
| BSRAM read, clock → output | 2.26 ns (no output register), 0.31 ns (output register) |
| Fabric: FF clock → Q / LUT4 | ~0.2 ns / ~0.3–0.5 ns |

(The DSP table is badly laid out in the PDF; read as 275/275/265 MHz for
C8/I7 and 220/220/211 MHz for C7/I6.)

Where the project stands (see `build_log.md` for measurements):

| Tier | Clock | Per image | What it takes |
|---|---|---|---|
| Now | 27 MHz (board crystal) | ~18 µs | nothing |
| + PLL | ~94–100 MHz | ~5 µs | `rPLL` instance, recompute `CLKS_PER_BIT` / `DEBOUNCE_CYCLES` |
| + pipelining | ~150–200 MHz (guess) | ~2.5–3.5 µs | register multiplier in/out, registered BSRAM output, split the layer input mux |
| Ceiling | 275 MHz | | not reachable in practice (routing, adder chains) |

Measured post-route Fmax is 130.75 MHz. The critical path is layer 2's
`in_idx` → `+1` → `x_addr2` → 64:1 mux over `l1_out` → `x_in2` (7.65 ns,
~half routing).

The multipliers' internal registers (`AREG`/`BREG`/`PIPE_REG`/`OUT_REG`) are
what the 275 MHz rating assumes, but Yosys never uses them: its Gowin mapping
(`share/yosys/gowin/dsp_map.v`) turns every `*` into a `MULT9X9` with `CLK`
tied to 0 and all registers off, and doesn't absorb neighbouring FFs. Using
them means instantiating `MULT9X9` directly in `neuron.v`, with a
behavioural model for simulation. Each enabled register adds one cycle of
MAC latency, which costs little here (~1–2 cycles per wave on top of
`NUM_INPUTS`).

## 9. Testbench / verification strategy

**Recommendation: golden-reference comparison against the trained model's own quantized (not fp32) output**, using a directed/random/exhaustive testbench methodology.

Key discipline: the RTL must be checked against the *quantized* model's output, not the original fp32 model — those legitimately disagree on some borderline examples due to quantization itself, and treating fp32-vs-RTL mismatches as bugs chases a ghost. The compiler script (§7) that emits the quantized weights should also emit a batch of quantized-reference input/output pairs (run the quantized model in Python, save inputs and expected outputs) as the testbench's golden vectors — directed cases (known-easy digits, known-ambiguous digits near a decision boundary) plus a random sample from the test set for broader coverage.

Verification happens bottom-up before the full network is ever simulated: the neuron module against hand/NumPy-computed dot products first, then the layer module, then the full network only once every layer passes independently.

## 10. Recalibration / online weight updates

**Recommendation: no backprop on FPGA for v1** — this is an inference accelerator, not a training one. But "recalibrate with new data" doesn't have to mean full on-device training; cheaper options are worth scoping explicitly as a v2 stretch rather than silently dropping the idea.

| Option | Pros | Cons |
|---|---|---|
| No recalibration (weights fixed at synth time) | Simplest possible v1 | Doesn't address recalibration at all |
| Full weight reload via UART (retrain in Python, re-quantize, push new BRAM contents at runtime) | Reuses the UART path already built for test vectors; no new math logic on the FPGA, just a write-enable path into weight BRAM | Real design work — needs runtime addressing into weight BRAM and a simple load protocol; the network module's BRAMs need to be writable, not just `$readmemh`-initialized ROM-like memory |
| On-device last-layer-only linear update (freeze hidden layers, lightweight update of just the final linear layer from new labeled examples) | A real, much cheaper form of online learning — essentially online logistic regression on frozen features, no backprop through the whole network | Real added scope — a gradient/update rule in hardware, however simple, is new math the accelerator doesn't otherwise need |
| Full on-device backprop | Most "complete" answer | Large scope increase for a project whose stated goal is inference |

Weight reload via UART is the practical v2 target — it's nearly free given the UART path already exists for test vectors, and directly satisfies "recalibrate with new data" without inventing new hardware math. Last-layer-only update stays a stretch goal; full backprop stays out of scope.

## 11. Suggested milestone order (v1)

1. Confirm actual Tang Nano 20K resource numbers (LUT4/BSRAM/multiplier availability) from the real Gowin datasheet — don't proceed on assumed numbers.
2. Build and verify the parameterized neuron module standalone (§3), checked against hand/NumPy-computed dot products (§9).
3. Build and verify the layer module (generate-instantiated neurons), then the network module, for a small fixed topology (§2).
4. Python side, in parallel: train a small MLP in PyTorch under WSL2 (§5) on a downsized/simplified classification task, PTQ to INT8 (§6).
5. Write the compiler script (§7): `state_dict()` → RTL parameters + `$readmemh` files, plus golden test-vector export for the testbench (§9).
6. Full-network simulation against golden vectors; only then synthesize and load onto hardware.
7. UART path for feeding live test input and reading back results; compare board output to the same golden vectors used in simulation.
8. BRAM-preload a test-image batch (§4 addendum) plus the on-chip sequencer to loop over it; measure and report BRAM-loop vs. UART latency/throughput per the methodology in §12.
9. Pipeline reactively based on nextpnr's timing report if/when needed (§8).
10. Stretch, in priority order: UART weight-reload (§10), CNN support (§2/§7), last-layer-only online update (§10).

## 12. Benchmarking methodology: BRAM-loop vs. UART latency/throughput

**Recommendation: measure and report both configurations side by side, on real hardware with a real synthesized clock frequency, not just simulated cycle counts.**

This is the project's central verification story: rather than only claiming the accelerator classifies digits, measure how fast it runs on its own, isolated from the host link, and separately measure what the host link costs on top of that.

**The two configurations:**

| Configuration | What it measures | Mechanism |
|---|---|---|
| UART-streamed | End-to-end latency/throughput including the host link | Host sends one input vector over UART, FPGA computes, FPGA sends the result back; repeat per image (§4) |
| BRAM-loop | The accelerator's own latency/throughput, with UART removed from the per-inference path | On-chip sequencer walks the preloaded image batch (§4 addendum) back-to-back; results latch into an on-chip buffer, read back over UART once after the whole batch completes |

**How to measure it, in increasing order of rigor:**

1. **Simulated cycle count**: in the golden-reference testbench (§9), count cycles between input-ready and output-valid on the valid/ready handshake, per inference.
2. **Real clock frequency**: take the achieved `Fmax` from nextpnr's post-route timing report (not an assumed clock period) and convert cycles to wall-clock time.
3. **On-hardware confirmation**: a free-running cycle counter on the FPGA, started on the first BRAM-loop input-valid and latched on the last output-valid, read back over UART alongside the classification results. This lets the simulated and hardware-measured cycle counts be checked against each other directly, rather than trusting simulation alone.
4. **Oscilloscope confirmation** (conditional on having a scope available): toggle a spare GPIO pin at inference-start/end and probe it directly — a third, independent measurement that doesn't rely on UART to report its own timing, so it also sanity-checks the counter-readback path itself. Cross-checking the scope trace against the `Fmax`-predicted cycle time and the on-chip counter is about as rigorous a latency claim as this setup can produce, and it produces literal artifacts (traces/screenshots) worth keeping.

**What to report:**

- Average latency per inference and steady-state throughput (images/sec), both configurations.
- The ratio between them (UART latency ÷ BRAM-loop latency) — quantifies what the host link costs on top of the accelerator's own speed.
- **Determinism / worst-case latency, not just the average**: this datapath has no data-dependent branching and no feedback loop (§8), and BRAM access latency is fixed, so every inference in the BRAM-loop batch should take an identical cycle count regardless of input. That's a falsifiable claim — record the cycle count for every image in the batch, not just the average, and confirm they're all equal.
- Resource cost of the benchmarking machinery itself: the sequencer FSM and extra BRAM are real LUTs/BSRAM, worth a one-line utilization note.

**Scope note:** this batch-preload UART path (bulk result dump after a BRAM-loop run) is a different UART use than the runtime weight-reload path in §10 — this one moves results out after the fact, §10 moves new weights in during operation. Keep them conceptually separate when scoping RTL work.

## 13. Open questions to resolve before/while building

- ~~Tang Nano 20K's actual LUT4/BSRAM/hardened-multiplier resources~~ —
  **resolved**: 20,736 LUT4, 15,552 FF, 828 Kbit BSRAM (46 blocks), 41,472
  bit S-SRAM, 2 PLLs, verified against [Sipeed's wiki](https://wiki.sipeed.com/hardware/en/tang/tang-nano-20k/nano-20k.html)
  (see README for the full table).
- ~~Whether the GW2AR-18C has any hardened multiplier resource at all~~ —
  **resolved**: yes, 48× hard 18×18 multipliers, so the MAC unit can use
  hard IP rather than being LUT-built.
- Exact input dimensionality for v1 (full 784-pixel MNIST vs. a downsampled/simplified input) — still open, depends on what fits once neuron fan-in cost is measured against the LUT/multiplier budget above.
- How many test images actually fit in the BRAM-preloaded batch (§4 addendum, §12) — still open, depends on real weight-BRAM usage once the network is sized, against the 828 Kbit total above.

## 14. v2: throughput/latency architecture (planning, 2026-09-27)

v1 status at this point: hardware-validated at 27 MHz (8/8, `build_log.md`
2026-09-27), 99 MHz PLL path Fmax-verified across 5 seeds (116–134 MHz,
all PASS) but not yet hardware-tested. Remaining v1 todo items (99 MHz
hardware test, §12 benchmark formalization, apicula upstream PR) are
independent of the v2 work below and can proceed in parallel.

**Current bottleneck data (measured/read against the RTL as of this date,
not estimates):**

- Per-image latency is 488 cycles = 392 (layer 1) + 64 (layer 2) + 32
  (layer 3), i.e. `NUM_INPUTS × TOTAL_WAVES` per layer. **Layer 1 is ~80%
  of total latency** — driven by both the most inputs (196) and needing 2
  waves (64 neurons over `WAVE_SIZE=48`).
- MULT9X9 usage (90/96, 93%) is exactly three *disjoint, dedicated*
  per-layer pools sized 48/32/10 (`network.v`'s three separate `layer`
  instances) — even though `sequencer.v` only ever runs one layer at a
  time, so at most 48 of those 90 are ever active simultaneously. The
  other ~42 sit idle whichever layer isn't currently running.
- Fmax-limiting critical path (confirmed still present in current RTL):
  `layer.v`'s `in_idx → in_idx+1 → x_addr` into `network.v`'s `x_addr2`,
  through a 64-wide mux over `l1_out`, registered into `x_in2`
  (`network.v:34,49`) — inter-layer address/mux logic, not `neuron.v`'s
  24-bit adders (the original LUT-usage suspicion was aimed at the wrong
  module).
- No cross-image overlap exists: `sequencer.v`'s FSM
  (`IDLE→CLEAR→START→WAIT→FINISH`) runs every layer of image N to
  completion before image N+1's layer 0 starts.

**Milestone order** (each isolated, its own commit, re-run full 17-testbench
suite + hardware accuracy check at every step, not just utilization/Fmax —
resource-sharing refactors are exactly what apicula#544 slipped through
simulation on):

| # | Milestone | Change | Hold constant | Measure |
|---|---|---|---|---|
| 0 | Baseline | none | — | LUT4/ALU/DFF/BSRAM/MULT9X9 %, Fmax (median of a few seeds), cycles/image (488), images/sec, accuracy — reused as the comparison point for every row below |
| 1 | Neuron-pool consolidation | Replace the 3 dedicated pools (48/32/10) with 1 shared pool (~48), muxed by `sequencer`'s active-layer state; still fully sequential | Cycle count/image, correctness | MULT9X9 ~90→48; LUT4/Fmax cost of the added layer-select mux (quantify before relying on the freed budget) |
| 2 | Double-buffer inter-layer activations | Second bank for `l1_out`/`l2_out`; check `cmd_ctrl.v`/UART host protocol for single-image-in-flight assumptions | No scheduling/compute change | BSRAM/LUT cost of the second bank alone, isolated from any throughput benefit |
| 3 | 2-stage cross-image overlap | Second physical pool (the ~48 MULT9X9 freed by M1, total ~96/96) lets image N+1's layer 1 start while image N is in layer 2/3, using M2's double buffers | — | Steady-state images/sec vs. M0 (expect well under 2x given layer 1's ~80% dominance — measure, don't assume); Fmax re-check (first milestone with two pools + two layer-select paths live at once) |
| 4 | Stretch — decide after M3's numbers | Either: (a) if overlap gain is small, spend the freed budget on a bigger layer-1 `WAVE_SIZE` instead; or (b) if overlap works and Fmax margin holds, extend to a 3rd concurrent stage | — | Depends on chosen branch |

**Independent side track** (no conflict with the above, can be slotted in
any time): UART weight-reload (§10) — separate risk/reward profile,
touches none of the modules above.

### M1 design: neuron-pool consolidation

Read against the current RTL (`sequencer.v`, `network.v`, `layer.v`,
`neuron.v`) to ground the split below in what actually exists today, not
a clean-sheet redesign.

**What stays exactly as-is.** Per-layer address generation is cheap
(counters/adders, no multipliers) and already lives in three independent
copies — `layer.v`'s `in_idx`/`wave_counter`/`w_base`/`start_n` — one per
`layer` instance in `network.v`. M1 keeps all three, unchanged, including
each layer's own `weight_bram`/`bias_bram` pair at its current shape
(196×2, 64×1, 32×1 words, `WIDTH = WAVE_SIZE_i*DATA_WIDTH`). No change to
the compiler's `.hex` export format, no widening of layer 2/3's memories
to 48 lanes. `network.v`'s per-layer `x_addr`/`x_in` wiring (the
`x_addr2 → l1_out` mux `sequencer` §14 already names as the Fmax-critical
path) is also untouched by M1 — that's M2/M3 territory, not this
milestone.

**What gets consolidated.** The three `generate`-loop neuron arrays
inside each `layer` instance (48 + 32 + 10 = 90 MULT9X9) are replaced by
one shared `neuron_pool` of 48 neuron+relu lanes. Only one of the three
per-layer controllers drives the pool at a time, selected by
`sequencer`'s existing `layer` register — today that register is
internal only (`sequencer.v:35`); M1's one-line sequencer change is to
expose it as a new output, `active_layer[1:0]`.

**The one real interface change: `neuron.v`'s `NUM_INPUTS`.**
`neuron.v` currently takes `NUM_INPUTS` as an elaboration-time parameter
and uses it only as a comparison constant (`neuron.v:54`,
`counter_n == NUM_INPUTS`). With a shared pool serially running layers
of 196/64/32 inputs, that can no longer be fixed at elaboration; it
becomes a runtime input port `num_inputs` (still `$clog2(196+1)`-wide,
sized for the worst case), fed from a 3-entry constant table indexed by
`active_layer`. This is a small, contained change — one comparison
operand — but it touches `neuron_tb.v` too, since the testbench
currently instantiates `neuron` with `NUM_INPUTS` as a parameter.

**Second knock-on: the partial-final-wave guard.** `layer.v`'s output
latch has a matching elaboration-time guard, `(w*WAVE_SIZE+k) <
NUM_NEURONS` (`layer.v:246`), that prevents unused physical slots in a
partial final wave from being latched anywhere. With one shared pool
serving three different `NUM_NEURONS` (64/32/10), this also becomes a
runtime comparison against a same-shaped 3-entry table. Cheap (one small
comparator per lane), but it's a second place the parameter-to-port
conversion has to land, not just `neuron.v`.

**Module split.**

- `neuron.v` — `NUM_INPUTS` parameter → `num_inputs` runtime port, as
  above.
- `layer_ctrl.v` (new, factored out of today's `layer.v`) — keeps the
  addressing FSM and the two `weight_bram`/`bias_bram` instances exactly
  as `layer.v` has them now, but no longer instantiates neurons itself.
  Instead it drives its `w_word`/`b_word`/`x_in`/`start_n` outputs into
  the shared mux, and its own `layer_out` register is written from the
  pool's demuxed `stage_out`. Three instances, one per layer, same as
  today's three `layer` instances.
- `neuron_pool.v` (new) — the single 48-lane neuron+relu array, plus the
  mux (`active_layer`-selected `x_in`/`w_word`/`b_word`/`start_n`/
  `num_inputs`, zero-extended from whichever layer's narrower bus is
  active) and demux (`stage_out` → the active `layer_ctrl`'s
  `layer_out`, gated by that layer's own `wave_counter`/`NUM_NEURONS`
  table entry, per the guard above) that used to be `layer.v`'s
  `generate` block.
- `network.v` — instantiates 3× `layer_ctrl` + 1× `neuron_pool` instead
  of 3× `layer`; gains the `active_layer` input.
- `sequencer.v` — exposes `layer` as `active_layer` output. One line.

**Explicit risk to hardware-verify, not just simulate.** M1 makes the
same physical MULT9X9 hard macros carry different layers' weight/input
operands within a single image, at runtime — this is exactly the shape
of bug apicula#544 already hit once (unregistered sign inputs → unsigned
product, silent in simulation, wrong only on real hardware, `todo.md`
2026-09-27). `neuron.v`'s core MAC cell (`acc + x_in*w_in`, still
combinational per-cycle) is unchanged by M1, so `tools/patch_gowin_pack.sh`
still applies unmodified — but the milestone table's "correctness"
column for M1 means an 8/8 hardware run, not just the testbench suite,
given that history.

No RTL changes made yet for any of the above; M1 is the next concrete
step whenever this resumes.
