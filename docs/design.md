# MNIST Inference Accelerator — Design Document

Status: v1 draft. Companion to `claude/verilog-exercises.md` (which already established the low-level building-block vocabulary this doc builds on: `mac_unit`/`mac_row`, Q-format fixed point, the `sat_add8` saturating adder, the valid/ready `reg_stage` handshake, the flattened-bus port convention, the 2×2 weight-stationary systolic array example, and `dotprod8_comb`). Nothing below should contradict that doc — where they overlap, this doc is the "how it fits into a whole system" view and `verilog-exercises.md` is the "how do I build the primitive" view.

Target board: Tang Nano 20K (Gowin GW2AR-18C). Exact LUT/BSRAM/DSP counts are **not asserted here** — I don't have a verified-current datasheet figure I trust enough to hard-code into a design doc, and this project's own guidelines say not to fabricate numbers. Treat "how many neurons fit" as an open question to be answered empirically with `yosys synth_gowin` + `nextpnr-himbaechel` utilization reports once the parameterized modules exist, not from a number I recall. First action item, before writing a single neuron: pull the actual datasheet and confirm LUT4 count, BSRAM block count/width, and whether the GW2AR-18C has any hardened multiplier (some Gowin parts do, some don't — this materially changes the MAC design, since a hardened multiplier vs. LUT-built multiplier is a real area/speed tradeoff, not just a footnote).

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

**Recommendation: small fully-connected MLP first (e.g. a shrunk MNIST — 784 inputs is almost certainly too many to fan into fabric directly; more likely a downsampled/PCA'd input, or a much smaller synthetic classification problem, feeding a 2–3 layer MLP with tens of hidden units). Treat CNN as an explicit phase-2 stretch goal, not part of v1.**

| Option | Pros | Cons |
|---|---|---|
| Single-layer perceptron (linear classifier) | Trivially simple, gets the whole pipeline (train→quantize→compile→RTL→board→verify) working end to end fastest | Not really "deep learning" — weak as a portfolio/interview story, won't hit good MNIST accuracy, doesn't exercise layer-to-layer handshaking at all |
| Small deep MLP (2–3 FC layers) | Exercises the real hard part — layer module → network module composition, valid/ready propagation across layers, per-layer quantization scale — while keeping addressing trivial (every neuron reads a flat vector) | Full 784-pixel input is a lot of MACs per neuron if done naively; needs either input downsampling or a multi-cycle (not fully-parallel) neuron to fit |
| CNN | The "correct" architecture for MNIST-grade accuracy, much stronger interview story if pulled off | Sliding-window addressing into BRAM, weight reuse across spatial positions, and pooling are each a real design problem on their own — doing them right *and* the MLP infrastructure *and* the toolchain in one pass is scope creep exactly of the kind `project_guidelines.md` warns against |

Why the MLP-first call: this project's stated goal is a working, verifiable, explainable pipeline — not state-of-the-art accuracy. A CNN's incremental engineering cost (im2col-style addressing or a true sliding-window MAC, weight-sharing logic, pooling logic) is orthogonal to everything else in this doc (quantization, the compiler, the handshake protocol, verification strategy) and can be bolted on later as "layer type 2" once the MLP skeleton is proven. Scoping it out now is a decision to state explicitly in interviews, with the reasoning above as the pro/con — that's a better answer than "I didn't get to it."

## 3. Module architecture: parameterized vs. per-size modules

**Recommendation: one parameterized neuron module, instantiated by a parameterized layer module via `generate`, instantiated by a network module — not separate hand-written modules per layer size.**

This directly extends the pattern already scoped in `verilog-exercises.md`: `mac_unit` as the atomic multiply-accumulate primitive, a `mac_row` (or here, a neuron) that reduces N of them, and `generate`/`genvar` to unroll a fixed instance count at compile time (the same technique already verified working in the ripple-carry-adder exercise). The neuron module takes `NUM_INPUTS`, `DATA_WIDTH`, and `ACC_WIDTH` as parameters; the layer module takes `NUM_INPUTS` and `NUM_NEURONS` and instantiates `NUM_NEURONS` copies of the neuron in a `generate for` loop; the network module instantiates however many layer instances the compiler decides, each with its own parameter set, chained together.

Ports use the flattened-bus convention already settled in `verilog-exercises.md` §1f (`input [NUM_INPUTS*DATA_WIDTH-1:0] x_flat`) rather than SystemVerilog unpacked array ports, for the same portability reason already established there.

| Approach | Pros | Cons |
|---|---|---|
| Parameterized neuron/layer/network (recommended) | One module to verify instead of N; changing hidden-layer width is a parameter edit, not new RTL; matches how the "compiler" script should work (emit parameter values + weight files, not bespoke code per layer) | Slightly harder to read/debug for someone unfamiliar with `generate`; a bug in the parameterized module is a bug everywhere it's instantiated |
| Hand-written module per layer size | Each module is simple to read in isolation | Does not scale — a network is architecture-search territory during training, and hand-writing a new module every time you change hidden width defeats the point of the "compiler" idea entirely; violates DRY for no real benefit here |

One real design question inside "parameterized": does each neuron compute all its MACs in one clock cycle (fully combinational or single-cycle dot product, like `dotprod8_comb`) or does it iterate one MAC per cycle through a single shared multiplier (the "B3b" sequential-one-MAC pattern already scoped in `verilog-exercises.md`)? That's a resource/latency tradeoff, not an architecture tradeoff — same module interface either way, different internals — and should be decided per-layer once the fan-in is known (a 20-input hidden layer is cheap to do fully parallel; a 784-input input layer probably is not, hence the input-downsampling note in §2).

## 4. Loading data onto the FPGA: UART vs BRAM-init vs Ethernet

**Recommendation: weights and biases via `$readmemh`-initialized BRAM at synthesis time for v1 (fixed at build time); UART for feeding test input vectors in and reading classification results back; Ethernet deferred, not because it's a bad idea but because it duplicates infrastructure the order-book project is already building and shouldn't be built twice in parallel.**

| Mechanism | Pros | Cons |
|---|---|---|
| BRAM `$readmemh` (weights) | Zero runtime loading logic — the compiler just emits a `.hex` file, Yosys/nextpnr bake it into initial BRAM contents; fastest to get working; matches "inference only, no on-device training" scope decision | Changing weights means re-synthesizing and reprogramming the board — no online recalibration this way (see §10) |
| UART (test vectors + results) | Already need *some* host↔FPGA channel to feed test images and read back the classification for verification; UART is simple, well-understood, and doesn't compete with anything else being built | Slow — fine for correctness testing, not representative of a "real" deployment's input rate, but that's not this project's goal |
| UART (weight *reload*, for recalibration) | Reuses the same interface already needed for test vectors instead of building a second path; enables the "recalibrate with new data" feature the user wants as an option | Still needs on-FPGA logic to write into BRAM at runtime instead of just at synthesis time — real added complexity, scope this as its own explicit sub-feature (see §10), don't assume it's free just because UART already exists |
| Ethernet | Would be architecturally reusable with the order-book project's MAC/PHY work — genuinely appealing for "build shared infrastructure once" | Building Ethernet ingest for two projects at once when neither RTL nor the Ethernet interface itself is proven yet is exactly the kind of scope-multiplication that makes both projects slower to reach a working v1. Also: MNIST inference doesn't need Ethernet's throughput — UART is not the bottleneck here the way it would be for a matching engine ingesting real market data |

The Ethernet angle is worth revisiting once the order-book project's Ethernet ingest path is actually working — at that point reusing a proven MAC/PHY block for a second project is cheap. Building it twice, unproven, simultaneously is not a shortcut.

## 5. Training stack: PyTorch vs TensorFlow, WSL2 vs Windows

**Recommendation: PyTorch, trained under WSL2 (not native Windows).**

PyTorch over TensorFlow: PyTorch's quantization tooling ecosystem is the more directly relevant one here — `torch.ao.quantization` for PTQ/QAT, and FPGA-quantization-aware toolchains like Brevitas/FINN (the same family of tools flagged as relevant precedent in `claude/reference-projects.md`'s hls4ml note) are PyTorch-native. hls4ml itself supports both Keras and PyTorch front ends, but the "quantize with hardware constraints in mind" tooling leans PyTorch. There's also the practical angle: PyTorch's `state_dict()` gives you plain, easily-introspectable tensors — exactly what a weights→RTL "compiler" script needs to walk — with no graph-freezing step in the way.

WSL2 over native Windows: the user's own recollection ("installing ML on Windows was annoying") matches the general experience — CUDA + cuDNN + PyTorch version pinning on native Windows has historically been fragile, whereas WSL2's CUDA passthrough to an NVIDIA GPU (the 3090 Ti) has been solid for several years now and gives a standard Linux `pip install torch` experience. It also keeps training on the same OS family as the rest of the toolchain already in use (Icarus Verilog, Yosys, nextpnr, per `claude/verilog-primer.md`), so there's one Linux environment to maintain instead of two. The one thing worth checking empirically rather than assuming: WSL2's GPU passthrough overhead is negligible for training workloads of this size (a small MLP on MNIST-scale data trains in seconds to low minutes even on CPU), so this decision barely matters for speed — it's really about avoiding install pain, and WSL2 wins that comparison cleanly enough not to need more justification than that.

| | PyTorch | TensorFlow |
|---|---|---|
| Quantization tooling relevant to FPGA export | Brevitas/FINN-style, PyTorch-native | Exists (TFLite quantization) but the FPGA-specific tooling ecosystem is thinner |
| Weight introspection for a custom compiler | `state_dict()`, plain tensors | Keras layer API, workable but an extra abstraction layer |
| User's stated preference | Already leaning this way | — |

| | WSL2 | Native Windows |
|---|---|---|
| Install friction | Standard Linux pip/conda flow | Historically fragile version-pinning (user's own past experience) |
| GPU passthrough | Mature CUDA passthrough | N/A (native, but that's not the blocker) |
| Toolchain consistency | Same OS family as iverilog/Yosys/nextpnr flow | Separate environment from the RTL toolchain |

## 6. Quantization

**Recommendation: post-training quantization (PTQ) to INT8 first, with QAT as a fallback only if PTQ accuracy loss turns out to be unacceptable for a network this small.**

For a network small enough to be a hobby-FPGA MLP, PTQ is very likely sufficient — QAT exists to recover accuracy lost to quantization on networks where that loss is large enough to matter, and a small MLP on a simplified classification task has enough headroom that simple calibrated PTQ (INT8 weights, INT8 activations, per-layer or per-channel scale factors derived from a calibration pass over training data) should land close to the fp32 baseline. QAT is more engineering (fake-quant nodes during training, more finicky training loop) for a benefit that may not be needed here — start with the cheaper option and only pay for QAT if measurement shows it's necessary. That "measure, then decide" framing is itself worth stating explicitly in an interview.

Fixed-point convention: reuse the Q-format (Qm.n) already established in `verilog-exercises.md`, with the already-noted rules — multiply gives Q(2m).(2n), renormalize with `>>>` (arithmetic shift, since these are signed), and saturate vs. truncate/round is a decision made once and applied consistently (recommend saturate on accumulation to avoid silent wraparound corrupting a classification, using the same `sat_add8`-style saturating-add pattern already built).

Activation function hardware cost — this is a real design axis, not a detail:

| Activation | Hardware cost | Notes |
|---|---|---|
| ReLU | Near-free (compare-and-select, `max(x,0)`) | Default choice for hidden layers unless the trained model specifically needs something else |
| Sigmoid / tanh | Needs a LUT-based or piecewise-linear approximation — real area cost and real accuracy-vs-resource tradeoff in the approximation | Avoid unless the trained architecture requires it; if it does, budget explicit design time for the approximation, don't treat it as a drop-in |
| Softmax | **Skip entirely at inference time for classification.** `argmax(logits) == argmax(softmax(logits))` since softmax is monotonic — softmax's exponentials and normalization are pure hardware cost for zero decision-changing benefit if all you need is the predicted class | Only implement softmax in hardware if you need calibrated probabilities out, not just a predicted label |

## 7. The "Python compiler" idea

**Recommendation: yes, build it — but scope it as a v1 fixed-architecture generator (weights/biases → RTL parameter values + `$readmemh` files for a network shape you specify), not a fully generic arbitrary-depth-and-width compiler.**

This is a real, industry-precedented pattern, not a nice-to-have side project — it's exactly what hls4ml and FINN do (flagged as directly relevant prior art in `claude/reference-projects.md`), and having built a small version of it yourself is a strong, concrete thing to describe in an interview: "I wrote a script that walks a PyTorch `state_dict()`, quantizes each layer's weights to INT8 with a calibrated per-layer scale, and emits both the `generate`-loop parameters and the `.hex` weight-init files consumed by the RTL — the same category of tool as hls4ml, scoped down to a fixed MLP topology."

Scope discipline matters here specifically because "generic compiler for arbitrary architectures" is an open-ended research problem (that's a large part of what hls4ml itself is) — a v1 that handles "N fully-connected layers, each with a chosen width and activation, all INT8" covers everything this project needs and is a finite, achievable target. Treat "support CNN layers in the compiler" as the same phase-2 stretch item as CNN support in the RTL itself (§2) — they're the same underlying scope decision made twice.

## 8. Pipelining — and a phrasing correction

One clarification before the recommendation: "I want to maximize latency" almost certainly means the opposite of what it says — you want to **minimize** latency (time from input-ready to output-ready) and/or **maximize throughput** (results per second, which matters more if you're pipelining to overlap multiple inferences). Worth being precise about which of the two you actually care about, because they lead to different design choices: minimizing single-inference latency argues against deep pipelining (more pipeline stages usually means the *first* result takes longer to emerge, even though steady-state throughput improves), while maximizing throughput argues for it. For a single-inference-at-a-time interactive demo, latency is probably what you care about; pipelining only pays off if you're streaming many inferences back-to-back.

**Recommendation: apply the decision framework already established in `verilog-exercises.md` §9 — write the datapath unpipelined first, then pipeline reactively based on what `nextpnr`'s actual critical-path timing report says needs it, rather than pipelining speculatively.** This MLP datapath has no feedback loop (data flows strictly layer-to-layer, unlike the systolic array's own feedback-containing structure, which is why that one was scoped to need its pipeline stages planned *before* writing RTL) — so the "measure first, then add registers where the critical path actually is" approach applies cleanly here, and is both less work and more defensible in an interview than guessing at pipeline depth up front ("I didn't pipeline until nextpnr's timing report showed the input layer's fan-in was the critical path, then I added one retiming stage there and re-checked" is a much better answer than "I pipelined everything by default").

## 9. Testbench / verification strategy

**Recommendation: golden-reference comparison against the trained PyTorch model's own quantized (not fp32) output, using the same directed/random/exhaustive testbench methodology already taught in the Verilog Foundations tutorial.**

The key discipline: the RTL must be checked against the *quantized* PyTorch model's output, not the original fp32 model — those will legitimately disagree on some borderline examples due to quantization itself, and treating fp32-vs-RTL mismatches as bugs will chase a ghost. The compiler script (§7) that emits the quantized weights should also be able to emit a batch of quantized-reference input/output pairs (run the quantized model in Python, save inputs and expected outputs), which becomes the testbench's golden vectors — directed cases (known-easy digits, known-ambiguous digits near a decision boundary) plus a random sample from the test set for broader coverage, mirroring the directed/random/exhaustive ladder already used throughout the tutorial's own testbenches.

Per-module verification should happen bottom-up before the full network is ever simulated: verify the neuron module against hand-computed (or NumPy-computed) dot products first — the same style of check already used for `dotprod8_comb` — then the layer module, then only assemble the full network once every layer passes independently. This is the same "verify everything, don't just assert" discipline this project has already caught real bugs with (both in the user's own submitted FSM code and in a factual error in the tutorial itself, found this session by not trusting an unverified "known" answer).

## 10. Recalibration / online weight updates

**Recommendation: confirmed out of scope for v1 — no backprop on FPGA, matching the user's own instinct that backprop is unneeded since this is inference-only. But "recalibrate with new data" doesn't have to mean full on-device training; there are cheaper options worth scoping as an explicit v2 stretch feature, not silently dropping the idea.**

| Option | Pros | Cons |
|---|---|---|
| No recalibration (weights fixed at synth time) | Simplest possible v1; nothing to design here | Doesn't address the "recalibrate during execution" feature the user wants at all |
| Full weight reload via UART (retrain in Python, re-quantize, push new BRAM contents at runtime) | Reuses the UART path already being built for test vectors; genuinely useful (e.g. swapping in a differently-trained network without reprogramming the bitstream); no new math logic on the FPGA, just a write-enable path into the weight BRAMs | Still real design work — needs a way to address into weight BRAM at runtime and a simple load protocol; the "network" module's BRAMs need to be writable, not just `$readmemh`-initialized ROM-like memory |
| On-device last-layer-only linear update (freeze all hidden layers, do a lightweight update of just the final linear layer's weights from new labeled examples) | A real, much cheaper form of "online learning" — last-layer-only updates are a well-known technique (essentially online logistic regression on frozen features) and avoid needing backprop through the whole network | Real added scope — a gradient/update rule in hardware, however simple, is new math the accelerator doesn't otherwise need; explicitly a stretch goal, not v1 |
| Full on-device backprop | Would be the most "complete" answer | Large scope increase for a hobby project whose stated goal is inference; correctly ruled out |

The middle option (full weight reload via UART) is nearly free given the UART path already exists for test vectors, and directly satisfies "recalibrate with new data" without inventing new hardware math — recommend that as the actual v1.1 target, with the last-layer-only update noted as a "if there's time" stretch and full backprop explicitly ruled out with the reasoning above ready to state in an interview.

## 11. Suggested milestone order (v1)

1. Confirm actual Tang Nano 20K resource numbers (LUT4/BSRAM/multiplier availability) from the real Gowin datasheet — don't proceed on assumed numbers.
2. Build and verify the parameterized neuron module standalone (§3), checked against hand/NumPy-computed dot products (§9).
3. Build and verify the layer module (generate-instantiated neurons), then the network module, for a small fixed topology (§2).
4. Python side, in parallel: train a small MLP in PyTorch under WSL2 (§5) on a downsized/simplified classification task, PTQ to INT8 (§6).
5. Write the compiler script (§7): `state_dict()` → RTL parameters + `$readmemh` files, plus golden test-vector export for the testbench (§9).
6. Full-network simulation against golden vectors; only then synthesize and load onto hardware.
7. UART path for feeding live test input and reading back results; compare board output to the same golden vectors used in simulation.
8. Pipeline reactively based on nextpnr's timing report if/when needed (§8).
9. Stretch, in priority order: UART weight-reload (§10), CNN support (§2/§7), last-layer-only online update (§10).

## 12. Open questions to resolve before/while building

- Tang Nano 20K's actual LUT4 / BSRAM / hardened-multiplier resources (see §0/§11.1) — unresolved, needs the real datasheet, not memory.
- Exact input dimensionality for v1 (full 784-pixel MNIST vs. a downsampled or synthetic simplification) — depends on what fits once neuron fan-in cost is measured, not decided in the abstract.
- Whether the Tang Nano 20K's fabric has any hardened multiplier resource at all, which changes whether `mac_unit` is "instantiate a hard IP multiplier" or "build one from LUTs" — directly affects how many neurons fit and is a prerequisite for §11 step 1.