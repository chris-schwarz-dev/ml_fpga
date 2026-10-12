#!/usr/bin/env bash
# Build trained model at a PLL frequency, program the board, run the batch check.
# Usage: tools/hw_try.sh <MHz> [seed]   (72 81 90 99 108 117 126 135 ... = 9*(FBDIV+1))
# Output: build/hw_<MHz>_s<seed>/ and build/hw_<MHz>_s<seed>.log
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
f="$1"; seed="${2:-1}"; PORT="${PORT:-COM4}"
export PATH="/c/Users/Chris/Downloads/oss-cad-suite/bin:/c/Users/Chris/Downloads/oss-cad-suite/lib:$PATH"
fb=$(( f / 9 - 1 ))
# VCO = f*ODIV must be 500..1250 MHz; pick largest legal ODIV from {2,4,8,16,32,48,64,80,96,112,128}
od=2; for o in 2 4 8 16 32; do v=$((f*o)); [ $v -ge 500 ] && [ $v -le 1250 ] && od=$o; done
out="$ROOT/build/${TAG:-hw}_${f}_s${seed}"; log="$out.log"
MODEL_DIR="$ROOT/rtl/generated" BAUD=${BAUD:-115200} USE_PLL=1 FREQ=$f PLL_IDIV_SEL=2 PLL_FBDIV_SEL=$fb PLL_ODIV_SEL=$od SEED=$seed OUT="$out" \
    bash "$ROOT/rtl/build.sh" > "$log" 2>&1
grep -E "LUT4|ALU:|DFF|BSRAM|MULT9X9|Max frequency|ERROR|rror" "$log"
[ -f "$out/mnist_accelerator.fs" ] || { echo "NO BITSTREAM"; exit 2; }
openFPGALoader -b tangnano20k "$(cygpath -m "$out/mnist_accelerator.fs")" >> "$log" 2>&1
sleep 2
python "$ROOT/tools/board.py" batch --port "$PORT" --num-images 8 --labels "$ROOT/rtl/generated/labels.hex" --clk-mhz "$f" --baud "${BAUD:-115200}" 2>&1 | tail -4 | tee -a "$log"
