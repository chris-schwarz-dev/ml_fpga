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

**Update, 2026-10-01: M1 through M4 are done.** All four milestones above
were implemented and hardware-verified (`build_log.md`: "v2 M1 neuron-pool
consolidation" through "v2 M4 64-lane/16-lane", plus the cross-version
hardware sweep). The shared-pool split landed as two pools rather than
one (`neuron_pool.v`: 64-lane pool A for layer 1 only, 16-lane pool B for
layers 2+3, `network.v`), not the single ~48-lane pool this section
originally sketched — sized that way once M3/M4 showed layer 1 benefits
from more lanes than layers 2/3 need. Best measured result: M4 @ 72 MHz,
322,689 images/sec, passing hardware (`build_log.md` sweep table). §15
picks up from here with a further brainstorm on throughput beyond v2.

## 15. v3 brainstorm: how fast could this possibly go? (2026-10-01, not a decision)

Prompted by comparing the FPGA path against the Arduino/CPU/GPU reference
implementations and asking what the actual throughput ceiling is, and
what keeping runtime weight-reload (§10) on the table actually costs.
None of this is built; every claim below is either read directly off the
current RTL/`build_log.md` or explicitly flagged as a hypothesis with a
stated way to test it, per this doc's usual rule (intro, §6, §8, §14).

### 15.1 Is BRAM read speed the current bottleneck?

**No — the evidence points elsewhere.**

- `weight_bram.v`'s read port is a single registered read (`rd_data <=
  mem[rd_addr]`), and Gowin's BSRAM is rated at 0.31 ns clock-to-output
  with the output register used (§8's datasheet table). At M4's passing
  72 MHz (13.9 ns period) that leaves a large margin — BRAM is
  comfortably fast enough for every clock this design has tried.
- The real per-layer cost is architectural, not a memory speed limit:
  `neuron.v` issues exactly one `x_in*w_in` product per clock for
  `num_inputs` cycles (its own header: "one x_in*w_in product per clock…
  for num_inputs cycles") — a layer with 196 inputs takes ~196 cycles
  *regardless of how fast the BRAM backing it is*, because the
  architecture is "1 MAC per lane per cycle," not "1 BRAM read per
  cycle." Doubling BRAM bandwidth wouldn't shorten this; reading 2
  inputs/cycle would need 2 MULT9X9 per lane instead — a different
  architecture, not a faster memory.
- The real, currently unresolved ceiling is the 72→81 MHz hardware cliff
  from the M1–M4 sweep (`build_log.md`, "Hardware sweep v1 vs M1-M4"):
  post-route STA reports 127–151 MHz Fmax for every build, but every
  version fails somewhere in 72–81 MHz on real silicon, and the gap is
  explicitly un-root-caused there ("Only one seed per point... may be
  placement luck rather than a real ceiling difference"). That gap — not
  BRAM throughput — is the open question worth chasing before investing
  in anything below, since it could invalidate Fmax assumptions for
  whatever comes next too.

Worth testing if this becomes a real blocker: isolate the
`w_rd_addr`→`w_word` path specifically (an on-chip capture, or
deliberately clocking only the BRAM read path at increasing frequency)
to see whether BRAM, rather than the MAC/mux path, is where the 81 MHz
failure actually originates. Not done yet.

### 15.2 Hardcoded weights vs. runtime weight-reload — what it actually costs today

Worth being precise here, because the current design already answers
half the question: **v1 through M4 have zero weight-rewrite overhead
today.** `weight_bram.v`'s write port exists (`we`/`wr_addr`/`wr_data`)
but is tied to `1'b0` in every `layer_ctrl.v` instantiation — "reserved
for UART weight reload" per its own header, never driven. Nothing about
today's throughput (322,689 img/s @ 72 MHz, M4) pays any tax for a reload
capability that doesn't exist yet. There's no "drop the requirement"
step to take — the requirement was never implemented.

The real fork is forward-looking:

| Path | What it unlocks | What it costs |
|---|---|---|
| **A. Keep weights in BRAM, add real UART/SPI reload (§10)** | Runtime recalibration without re-synthesizing; current architecture unchanged | Nothing on steady-state throughput (reload is paused/out-of-band) — only adds reload-time latency, amortized over however many inferences happen between recalibrations. Needs the addressing/load-protocol work §10 already scopes. |
| **B. Bake weights in as Verilog constants, not BRAM contents** | `x_in * w_in` becomes `x_in * <constant>`, which Yosys/ABC collapse into a shift-add network instead of a MULT9X9+BRAM-read, freeing every hard multiplier and all weight BSRAM — the lever behind §15.3/§15.4 | Permanently gives up runtime reload — any weight change needs a new synthesis + reprogram, the same tradeoff v1's original BRAM `$readmemh` decision already made (§4), just one notch more fixed |

So "absolute fastest" and "fastest with weight-reload" aren't two points
on one curve so much as two different architectures: A is today's
architecture plus a reload path bolted on (cheap, no steady-state cost);
B is a different datapath (constants instead of memory) trading reload
away for a shot at much higher throughput via §15.3/§15.4. §15.7 compares
them on that basis.

### 15.3 Fully unrolling layers 2 and 3

Layer 1 dominates MAC count (196×64 = 12,544) versus layer 2 (64×32 =
2,048) and layer 3 (32×10 = 320) — layer 1 alone is ~84% of total MACs.
Unrolling the smaller two into one constant-multiply (§15.2.B) per
weight, computed in parallel in a single cycle or a short pipeline,
removes their serial cost entirely — they'd stop being
`NUM_INPUTS`-cycle loops and become combinational (or 1-2 cycle
pipelined) blocks.

Hard-multiplier path (if weights stayed in BRAM/runtime and this just
meant "more lanes"): the design has 96 MULT9X9 total (48 physical 18×18
DSPs, each split for 8-bit operands — the `90/96` and `80/96` usage
figures already in §14/`build_log.md` use this count). Fully unrolling
layer 2 (2,048 multiplies) or layer 1 (12,544) this way is nowhere close
to feasible. Even layer 3 alone (320) is 3.3x over budget. **Full unroll
of any of these layers is only feasible via constant-weight shift-add
logic (§15.4), not more hard multipliers.**

Constant-multiply path: unmeasured — needs an actual synthesis run. An
8-bit × 8-bit constant multiply typically costs on the order of a
handful of LUTs depending on the constant's bit pattern, which suggests
layer 3's 320 weights are cheap (likely low thousands of LUT4, affordable
against the 20,736 budget), layer 2's 2,048 weights are a much bigger
bite (could be a large fraction of the whole budget), and layer 1's
12,544 is very likely infeasible to fully unroll this way at all. **This
is a hypothesis, not a measurement — the actual test is synthesizing one
unrolled, constant-weight layer 3 in isolation and reading Yosys's
utilization report**, the same empirical discipline §13/§14 already use
elsewhere in this doc.

### 15.4 Shift-based multiplication

The same idea as §15.2.B and §15.3's constant path, stated as a hardware
technique: when a weight is a compile-time constant rather than a BRAM
value, `x * w` for constant `w` is not a general multiply — Yosys/ABC
already turn constant multiplication into a shift-and-add network
automatically (standard constant-coefficient multiplier synthesis), with
no RTL change beyond making the weight a Verilog literal instead of a
`rd_data` wire. That's a compiler-script change (emit one `assign
prod_i = x_in * 8'sd<weight>;` line per weight instead of a `.hex`
file), not new multiplier RTL.

A further, deliberate restriction — weights constrained to powers of two,
or ternary {-1, 0, +1} — shrinks this further: a power-of-two weight
multiply is a pure wire shift (zero LUTs for the "multiply" itself, just
an adder-tree input), and a ternary weight multiply is a 2:1 mux (pass,
negate, or zero `x_in`) — both cheaper than even a shift-add network for
an arbitrary 8-bit constant. That's a training-time constraint, though
(the model has to learn power-of-two or ternary weights via a
quantization-aware rounding rule) — §15.5 covers the accuracy side of
restricting weights this aggressively.

### 15.5 INT4 and binary weights — accuracy, framed as an open experiment

No INT4 or binary/ternary scaffolding exists yet in `quantize.py`
(confirmed — it hardcodes 8-bit symmetric PTQ: `np.clip(np.round(w /
s_w), -128, 127)`, `b_lim` sized off ±128). Extending it to lower
bit-widths is new Python work, not something to assume already covered.

What's known vs. what isn't:

- The project's own INT8 result (fp32 97.14% → INT8 97.17%, §6/README)
  shows this network has real headroom at 8 bits — PTQ cost essentially
  nothing.
- **INT4 via naive PTQ** (same symmetric-clip-and-round scheme, `±7`
  instead of `±127`): plausible small-to-moderate accuracy loss, likely
  still usable for MNIST given how overparameterized this MLP is for the
  task, but *not measured* — 4 bits is a big enough step down that naive
  PTQ (no calibration beyond the existing shift search) could behave
  differently than INT8's near-zero-loss case, especially with a
  per-tensor scale clipping more of the weight distribution.
- **Binary (±1) or ternary ({-1,0,1}) weights via naive post-training
  conversion of the existing fp32/INT8-trained model**: likely to perform
  badly — binarization this aggressive is normally a *training-time*
  technique (BinaryConnect/XNOR-Net-style methods report ~98%+ on MNIST,
  but only when the network is trained with a binarization-aware rule,
  typically `sign()` in the forward pass with a straight-through-estimator
  gradient in the backward pass). Converting an already-trained model to
  binary weights post-hoc, with no retraining, is a weaker claim — expect
  a real accuracy hit, size unknown without testing.
- **The actual test**: extend `quantize.py` with an INT4 variant (cheap —
  same code path, different clip bound and bit width) and a
  binary/ternary variant that requires retraining (`train.py` with a
  fake-quant/STE weight constraint during training, not just a post-hoc
  clip), then run both through the existing `reference.py`/accuracy
  pipeline before writing any RTL. Pure Python-side experiment — no FPGA
  time needed to get the first, most important number: does accuracy
  survive at all.

**What binary weights would unlock in hardware, if accuracy holds:** a
binary-weight MAC is `x_in` XNOR'd with the weight bit then summed
(popcount) — no multiplier at all, the cheapest possible per-weight
hardware, cheaper even than a shift. Combined with §15.4's constant-weight
idea, a binary-weight layer could plausibly be fully unrolled as a
popcount tree even at layer-1 scale (12,544 single-bit weights is a very
different LUT budget than 12,544 8-bit constant multiplies) — the one
path that could plausibly make *full* model parallelization (every
layer, every neuron, in one pass) fit the 20,736 LUT4 budget. It's also
the path with the least certain accuracy story, so it stays last in
priority until §15.5's Python-side experiment reports a number.
**Tested and found false for full-network unroll — see §15.5.1.**

### 15.5.1 Measured: binary-weight full unroll resource cost — hypothesis falsified (2026-10-01)

Built `sum_tree.v`/`binary_neuron.v`/`binary_layer.v`/`binary_network.v`
(conditional-negate MAC instead of XNOR+popcount, functionally
equivalent for ±1 weights; fully unrolled, 3-stage pipelined, 1
image/clock). Simulation confirms it works architecturally: 2-cycle
latency, new correct label every clock, `binary_network_tb.v` ALL PASS
(`build_log.md`, 2026-10-01 entry).

Synthesis (`synth_gowin -run :map_luts; abc -lut 4:8`, oss-cad-suite
Yosys) of just a layer-3-sized (32→10, the *cheapest* of the three)
fully-unrolled instance measured **5,091 LUT4-equivalents, 878 ALU
cells, 0 BSRAM** — already 25% of the whole chip's 20,736-LUT4 budget
for the smallest layer alone. A controlled comparison spliced the same
weights in as true Verilog elaboration-time constants instead of a
`$readmemb`-loaded `reg` array (to isolate whether constant folding was
the problem) and got **7,533 LUT4 — worse**, not better. So the cost
isn't a constant-folding failure; it's that every one of the
196×64+64×32+32×10 = 14,912 weighted terms in this network needs real
per-term conditional-negate-and-add logic once nothing is
time-multiplexed, constant weights or not. Extrapolating layer 3's
measured per-term LUT cost by term count (not independently synthesized
for layers 1/2) puts the full network around 237,000 LUT4, ~11.4x the
Tang Nano 20K's entire budget — a full attempt at the real 3-layer
geometry also empirically ballooned past 680,000 pre-optimization cells
and was killed without finishing, consistent with that extrapolation.

**Conclusion: full combinational unroll of the whole network is not
resource-feasible on this FPGA, even with binary weights removing every
hard multiplier (0 MULT9X9 used, vs. 80-90 in the serial/wave
architecture).** The binary-weight RTL above is correct and kept as a
standalone, simulation-verified reference (not wired into
`mnist_accelerator.v`) — but "absolute fastest" on this chip still means
*some* time-multiplexing (partial unroll, §15.6's first bullet, or the
existing v2 M-series pool architecture), not a single-cycle fully
unrolled network. Real MNIST accuracy of binarized weights (§15.5) was
not measured — no trained/binarized checkpoint exists — this finding is
about resource cost only, independent of accuracy.

### 15.6 Other things worth testing

- **Partial unroll as a middle ground**: instead of fully unrolling layer
  2 (32-wide) or layer 3 (10-wide), widen the existing shared-pool lane
  count (64 for pool A, 16 for pool B today) using the ~16 free MULT9X9
  (80/96 used) — a cheap, incremental step that doesn't need the
  constant-weight rework at all, and shows up directly in the existing
  hardware-sweep methodology (`build_log.md`'s sweep table).
- **Root-causing the 72→81 MHz hardware cliff** (§15.1) before investing
  in any of the above — if it's a real timing issue rather than placement
  luck, a fully-unrolled constant-weight design could hit a *different*
  ceiling for unrelated reasons (e.g. wide adder-tree fan-in instead of
  BSRAM/mux paths), and 72 MHz wouldn't transfer as a baseline assumption
  anyway.
- **Measuring the Arduino/CPU/GPU reference points on the same metric**
  (images/sec, and energy/image if feasible) — "how fast could the FPGA
  go" is more useful stated relative to what the other three
  implementations already achieve; `tools/cpu_int8_benchmark.cpp`,
  `tools/gpu_int8_benchmark.cu`, and `arduino/mnist_uno/mnist_uno.ino`
  exist but (per `todo.md`, possibly stale) hadn't been run as of its
  last update — running them gives the comparison a denominator worth
  having.
- **Power/energy-per-inference**, if current-sense measurement is
  feasible on this setup — a fully-parallel design trades LUT count for
  cycle count, which could plausibly *increase* energy per inference even
  while decreasing latency (more switching logic active per cycle) —
  worth knowing before calling an unrolled design strictly "better."
- **Accuracy-vs-throughput as one combined sweep**, not two separate
  questions — report accuracy *and* images/sec for INT8 (today), INT4,
  and binary/ternary side by side, since a throughput win that costs
  several accuracy points is a different decision than one that costs
  none.

### 15.7 Comparison plan: absolute-fastest vs. fastest-with-weight-reload

Following §12's existing rigor ladder (simulated cycles → real Fmax →
on-chip counter → scope), extended to two architectures instead of two
UART configurations:

| Configuration | Architecture | Weight reload | Status |
|---|---|---|---|
| **Fastest-with-reload** | Today's BRAM-backed, shared-pool architecture (M4) + §10's UART (or SPI, §15.8) reload path added | Yes, paused/out-of-band | No-reload case known today (322,689 img/s @ 72 MHz, M4); re-measure once reload is added to confirm it doesn't regress steady-state throughput (§15.2 argues it shouldn't, since the write port is already wired-but-idle) |
| **Absolute fastest** | Constant-weight (§15.2.B), fully or partially unrolled layers 2/3 at minimum (§15.3), lower-precision weights if §15.5's accuracy check passes (§15.4/§15.5) | No — any weight change needs re-synthesis | **Full unroll measured infeasible (§15.5.1, 2026-10-01): binary-weight layer 3 alone = 5,091 LUT4, ~25% of chip budget; full network extrapolates to ~11.4x the LUT4 budget.** "Absolute fastest" now means partial unroll / wider pools (§15.6), not full unroll. |

Measure both the same way §12 already does (simulated cycles → nextpnr's
actual Fmax for *that specific* design, not reused from M4 → on-chip
counter → scope) — §15.1/§15.6 both note that a redesigned datapath's
critical path and achievable Fmax aren't safe to assume from M4's
numbers.

### 15.8 SPI vs. UART for the weight-reload path (§10 addendum)

If/when §10's reload path gets built, SPI is worth considering instead
of UART:

| | UART | SPI |
|---|---|---|
| Throughput | Bit-rate limited by baud (the existing link runs well under 1 Mbit/s class rates) | Clocked, full-duplex, typically MHz-rate — materially faster bulk transfer for a whole weight set |
| Existing infrastructure | Already used for test vectors (§4) and results (§12) — reusing it for reload needs no new pins/IP | Not currently wired on this board's `.cst` (no SPI pins assigned) — needs new pin planning and a simple SPI slave/master block, net-new RTL |
| When it matters | Reload is already out-of-band/paused per §15.2 — its speed doesn't affect steady-state throughput at all, only how long a recalibration pause takes | Only if recalibration needs to happen often enough that UART's transfer time becomes the dominant cost (frequent online updates rather than occasional offline retraining pushes) |

Given reload is explicitly out-of-band (§15.2, §10), UART's lower
throughput is unlikely to matter unless recalibration frequency turns out
to be high — not worth building until §10 itself is prioritized, but
worth keeping in mind as a drop-in replacement for the link layer
specifically, not the addressing/protocol logic around it.
