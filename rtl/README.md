# rtl

Verilog for the MNIST accelerator (196 -> 64 -> 32 -> 10, INT8) on the
Tang Nano 20K. Architecture: `docs/design.md` §3 and §11.

- `src/`   RTL: `neuron` -> `layer` -> `network`, plus sequencer, image/result
           BRAMs, UART (`cmd_ctrl`, `dump_ctrl`) and the top `mnist_accelerator`
- `sim/`   Icarus testbenches; `sim/run_tests.sh` runs them all, and also
           the `trained` bench when `rtl/generated/` exists
- `generated/`  compiler output (gitignored): `cd python && PYTHONPATH=src python -m mnist_fpga.compile`
- `build.sh`    yosys + nextpnr + gowin_pack; `MODEL_DIR=rtl/generated rtl/build.sh`
                builds the trained model (see the header for options)
