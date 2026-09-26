# Project: MNIST FPGA inference accelerator (Tang Nano 20K)

Project conventions and design doc: `docs/conventions.md` and
`docs/design.md` — read both before proposing architecture changes.

## Build/debug log (`docs/build_log.md`)

After any synthesis, place-and-route, simulation or toolchain run that
reveals a problem or changes a measured number, append a short dated
entry to `docs/build_log.md` (newest last):

- **Problem**: what failed or looked wrong, with the key numbers/messages
- **Cause**: root cause, and how it was confirmed (or "unconfirmed")
- **Change**: what was changed (files, one line each)
- **Result**: measured outcome (utilization, Fmax, violations, tests)

Keep entries short. Record numbers as measured, not estimated, and note
the commit and tool versions when they matter.
