# Project conventions

Full design doc with decisions/tradeoffs: [`design.md`](design.md) — read it
before proposing architecture changes.

Conventions I'm following throughout:

- Parameterized `neuron` -> `layer` -> `network` modules via `generate`, not
  per-size modules. Flattened-bus ports, not SV array ports.
- Q-format fixed point, saturate on accumulate.
- PTQ to INT8 first; skip softmax (argmax-invariant).
- No pipelining until `nextpnr`'s timing report says the critical path
  needs it (no feedback loop in this datapath).
- Golden-reference testbenches only, checked against the *quantized*
  PyTorch model's output, not fp32.

Toolchain: Icarus Verilog + GTKWave (sim), Yosys, nextpnr-himbaechel
(Gowin), openFPGALoader. See `design.md` for the rest.
