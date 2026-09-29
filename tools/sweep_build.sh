#!/usr/bin/env bash
# Build one commit at several clock frequencies for the hardware sweep.
# Usage: tools/sweep_build.sh <name> <commit>   (frequencies in MHz: SWEEP_FREQS)
# Output: build/sweep/<name>_<MHz>.fs and build/sweep/<name>.txt (util + Fmax).
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
name="$1"; commit="$2"
SWEEP_FREQS="${SWEEP_FREQS:-27 54 63 72 81}"
wt="$ROOT/build/sweep/wt_$name"
mkdir -p "$ROOT/build/sweep"
[ -d "$wt" ] || git -C "$ROOT" worktree add --detach "$wt" "$commit" >/dev/null
mkdir -p "$wt/build"; cp -r "$ROOT/build/chipdb" "$wt/build/"
: > "$ROOT/build/sweep/$name.txt"
for f in $SWEEP_FREQS; do
    case $f in            # IDIV=2 -> PFD 9 MHz; f = 9*(FBDIV+1); VCO = f*ODIV in 500-1250
        54) pll="PLL_FBDIV_SEL=5 PLL_ODIV_SEL=16";;
        63) pll="PLL_FBDIV_SEL=6 PLL_ODIV_SEL=16";;
        72) pll="PLL_FBDIV_SEL=7 PLL_ODIV_SEL=16";;
        81) pll="PLL_FBDIV_SEL=8 PLL_ODIV_SEL=8";;
        *)  pll="";;
    esac
    use=1; [ "$f" = 27 ] && use=0
    out=$(env USE_PLL=$use FREQ=$f PLL_IDIV_SEL=2 $pll bash "$wt/rtl/build.sh" 2>&1)
    if [ -f "$wt/build/fpga/mnist_accelerator.fs" ]; then
        cp "$wt/build/fpga/mnist_accelerator.fs" "$ROOT/build/sweep/${name}_$f.fs"
        rm -f "$wt/build/fpga/mnist_accelerator.fs"
        echo "== $name $f MHz: built" >> "$ROOT/build/sweep/$name.txt"
    else
        echo "== $name $f MHz: BUILD FAILED" >> "$ROOT/build/sweep/$name.txt"
    fi
    echo "$out" | grep -E "LUT4|ALU:|DFF|BSRAM|MULT9X9|Max frequency|ERROR" >> "$ROOT/build/sweep/$name.txt"
done
echo DONE >> "$ROOT/build/sweep/$name.txt"
