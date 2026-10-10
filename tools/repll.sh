#!/usr/bin/env bash
# Re-clock an already placed-and-routed build: rewrite the rPLL dividers in its
# pnr.json and repack. Placement is unchanged, so this isolates "does THIS
# placement work at f MHz" from placement luck, in ~1 min instead of ~25.
# UART CLKS_PER_BIT stays the one the build was made with, so the real baud is
# f*1e6/CLKS_PER_BIT: pass that to board.py --baud (this script prints it).
# Usage: tools/repll.sh <build_dir> <MHz> <build_clks_per_bit>
#   e.g. tools/repll.sh build/hw_72_s1 99 625   -> build/hw_72_s1/re99.fs
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
dir="$1"; f="$2"; cpb="$3"
export PATH="/c/Users/Chris/Downloads/oss-cad-suite/bin:/c/Users/Chris/Downloads/oss-cad-suite/lib:$PATH"
fb=$(( f / 9 - 1 )); od=2
for o in 2 4 8 16 32; do [ $((f*o)) -le 1250 ] && [ $((f*o)) -ge 500 ] && od=$o; done
python - "$dir/pnr.json" "$dir/re$f.json" $fb $od <<'PY'
import json, sys
src, dst, fb, od = sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4])
d = json.load(open(src)); n = 0
for m in d["modules"].values():
    for c in m["cells"].values():
        if c["type"] == "rPLL":
            c["parameters"]["FBDIV_SEL"] = format(fb, "032b")
            c["parameters"]["ODIV_SEL"] = format(od, "032b"); n += 1
assert n == 1, n
json.dump(d, open(dst, "w"))
PY
gowin_pack -d GW2A-18C -o "$(cygpath -m "$dir/re$f.fs")" "$(cygpath -m "$dir/re$f.json")" 2>&1 | grep -v Warn | grep -v warn || true
echo "bitstream $dir/re$f.fs  (FBDIV=$fb ODIV=$od VCO=$((f*od)) MHz)  host baud = $(( f*1000000 / cpb ))"
