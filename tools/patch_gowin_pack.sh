#!/usr/bin/env bash
# Patch apycula's gowin_pack.py for the GW2A MULT9X9 unsigned-multiply bug
# from https://github.com/YosysHQ/apicula/issues/544 (see docs/build_log.md,
# 2026-09-27 "Root cause found").
#
# The bug: on GW2A-18C, a MULT9X9 with unregistered sign inputs (ASIGN_REG=0,
# BSIGN_REG=0 -- a combinational signed multiply, e.g. one MAC per cycle
# with no pipeline register, as rtl/src/neuron.v does) computes an UNSIGNED
# product regardless of ASIGN/BSIGN, because set_mult9x9_attrvals() only
# bypasses the sign-input register when it *is* used, never when it isn't --
# leaving it in circuit, unclocked, holding 0. This silently corrupts any
# multiply with a negative operand. It is not caught by simulation (which
# uses generic Verilog semantics, not the hardware MULT9X9 primitive).
#
# This script patches the apycula install in place (not a derived artifact
# like build_patched_chipdb.sh's chipdb, so there's nothing to rebuild) and
# is idempotent: safe to re-run, no-ops if already patched, errors loudly if
# the surrounding code no longer matches (e.g. after an apycula upgrade) so
# a stale patch is never silently skipped or double-applied.
#
# Needs: OSS CAD Suite. Run from the repo root (Git Bash):
#   tools/patch_gowin_pack.sh

set -euo pipefail

OSS_CAD="${OSS_CAD:-/c/Users/Chris/Downloads/oss-cad-suite}"
PY="$OSS_CAD/lib/python3.11.exe"
TARGET="$OSS_CAD/lib/python3.11/site-packages/apycula/gowin_pack.py"

[ -f "$TARGET" ] || { echo "no $TARGET -- check OSS_CAD"; exit 1; }

"$PY" - "$TARGET" <<'EOF'
import sys
path, = sys.argv[1:]
src = open(path, encoding="utf-8", newline="").read()

marker = "apicula#544"
if marker in src:
    print("already patched")
    sys.exit(0)

bad = """            val = int(cell_parms.get(f'{r}SIGN_REG', '0'), 2)
            if val:
                attr_vals.append(AttrVal(f'CEMUX_{r}SIGN{pair_idx}1', ce_val))
                attr_vals.append(AttrVal(f'CLKMUX_{r}SIGN{pair_idx}1', clk_val))
                attr_vals.append(AttrVal(f'RSTMUX_{r}SIGN{pair_idx}1', reset_val))
                if sync_mult_reset:
                    attr_vals.append(AttrVal(f'RSTGENMUX_{r}SIGN{pair_idx}1', 'SYNC'))

        val = int(cell_parms.get('PIPE_REG', '0'), 2)"""

good = """            val = int(cell_parms.get(f'{r}SIGN_REG', '0'), 2)
            if val:
                attr_vals.append(AttrVal(f'CEMUX_{r}SIGN{pair_idx}1', ce_val))
                attr_vals.append(AttrVal(f'CLKMUX_{r}SIGN{pair_idx}1', clk_val))
                attr_vals.append(AttrVal(f'RSTMUX_{r}SIGN{pair_idx}1', reset_val))
                if sync_mult_reset:
                    attr_vals.append(AttrVal(f'RSTGENMUX_{r}SIGN{pair_idx}1', 'SYNC'))
            else:
                # Bypass the sign input register, as the other DSP handlers
                # do; without this it stays in circuit, unclocked, and the
                # multiply is unsigned regardless of ASIGN/BSIGN
                # (apicula#544).
                sign_idx = pair_idx * 3 + (0 if r == 'A' else 1)
                attr_vals.append(AttrVal(f'CINBY_{sign_idx}', "ENABLE"))
                attr_vals.append(AttrVal(f'CINNS_{sign_idx}', "ENABLE"))

        val = int(cell_parms.get('PIPE_REG', '0'), 2)"""

n = src.count(bad)
if n != 1:
    sys.exit(f"expected 1 match for the unpatched set_mult9x9_attrvals block, "
              f"found {n} -- apicula updated? check issue #544 for the current fix")

open(path, "w", encoding="utf-8", newline="").write(src.replace(bad, good))
print("patched gowin_pack.py (MULT9X9 sign-register bypass)")
EOF
