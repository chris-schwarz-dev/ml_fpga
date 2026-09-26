#!/usr/bin/env bash
# Rebuild nextpnr's GW2A-18C chip database with the BSRAM hold-timing fix
# from https://github.com/YosysHQ/nextpnr/issues/1803 (see
# docs/build_log.md, 2026-09-25 "False hold violations").
#
# The bug: in himbaechel/uarch/gowin/gowin_arch_gen.py, create_timing_info()
# adds the dual-port B address checks with `sp` instead of `dp`, so every
# single-port BSRAM (SP/SPX9) gets 4 duplicate hold arcs per address pin and
# nextpnr reports false hold violations. This script applies that one-line
# fix to the nextpnr source matching the installed binary and regenerates
# the database. Use the result with:
#   nextpnr-himbaechel --chipdb build/chipdb/chipdb-GW2A-18C.bin ...
#
# Needs: git, g++ (e.g. MSYS2 mingw64), OSS CAD Suite (its bundled Python
# has apycula). Run from the repo root (Git Bash): tools/build_patched_chipdb.sh
# Takes ~2 minutes.

set -euo pipefail

OSS_CAD="${OSS_CAD:-/c/Users/Chris/Downloads/oss-cad-suite}"
DEVICE=GW2A-18C
OUT_DIR="build/chipdb"
WORK="build/nextpnr-src"
PY="$OSS_CAD/lib/python3.11.exe"
export PATH="$OSS_CAD/bin:$OSS_CAD/lib:$PATH"

# nextpnr source must match the installed binary, e.g.
# "(Version nextpnr-0.11.1-30-g3e53a0bf)" -> 3e53a0bf
COMMIT=$(nextpnr-himbaechel --version 2>&1 | sed -n 's/.*-g\([0-9a-f]\{7,\}\).*/\1/p')
[ -n "$COMMIT" ] || { echo "can't read nextpnr commit from --version"; exit 1; }
echo "installed nextpnr commit: $COMMIT"

if [ ! -d "$WORK/.git" ]; then
    git clone -q --filter=blob:none --no-checkout https://github.com/YosysHQ/nextpnr.git "$WORK"
    git -C "$WORK" sparse-checkout set himbaechel bba
fi
git -C "$WORK" fetch -q origin
git -C "$WORK" checkout -q "$COMMIT"

GEN="$WORK/himbaechel/uarch/gowin/gowin_arch_gen.py"
GEN_FIXED="$WORK/himbaechel/uarch/gowin/gowin_arch_gen_holdfix.py"
BBASM_SRC="$WORK/bba/main_noboost.cc"

"$PY" - "$GEN" "$GEN_FIXED" "$WORK/bba/main.cc" "$BBASM_SRC" <<'EOF'
import sys
gen, gen_fixed, bba_src, bba_out = sys.argv[1:]

# 1) the timing fix: exactly one occurrence, or stop (already fixed upstream?)
bad = 'add_bram_bus_input(sp, "CLKB", "ADB", 14, "clkb_adb")'
good = 'add_bram_bus_input(dp, "CLKB", "ADB", 14, "clkb_adb")'
src = open(gen, encoding="utf-8", newline="").read()
n = src.count(bad)
if n != 1:
    sys.exit(f"expected 1 buggy ADB line, found {n} -- fixed upstream? check issue #1803")
open(gen_fixed, "w", encoding="utf-8", newline="").write(src.replace(bad, good))

# 2) bbasm without boost::program_options (only used for argv parsing)
src = open(bba_src, encoding="utf-8").read()
a = src.index("    namespace po = boost::program_options;")
b = src.index("    if (files.size() != (writeE ? 3 : 2))")
argv = '''    bigEndian = false;
    std::vector<std::string> files;
    for (int i = 1; i < argc; i++) {
        std::string s = argv[i];
        if (s == "-b" || s == "--be") bigEndian = true;
        else if (s == "-l" || s == "--le") bigEndian = false;
        else if (s == "-c") writeC = true;
        else if (s == "-e") writeE = true;
        else if (s == "-v") verbose = true;
        else if (s == "-d") debug = true;
        else files.push_back(s);
    }
'''
src = src[:a] + argv + src[b:]
open(bba_out, "w", encoding="utf-8").write(src.replace("#include <boost/program_options.hpp>\n", ""))
print("patched gowin_arch_gen.py (sp -> dp) and bbasm")
EOF

g++ -O2 -std=c++17 -o "$WORK/bbasm.exe" "$BBASM_SRC"

mkdir -p "$OUT_DIR"
echo "generating $DEVICE database (~1 min)..."
"$PY" "$GEN_FIXED" -d "$DEVICE" -o "$WORK/chipdb-$DEVICE.bba" 2> "$WORK/gen.log" \
    || { cat "$WORK/gen.log"; exit 1; }
"$WORK/bbasm.exe" -l "$WORK/chipdb-$DEVICE.bba" "$OUT_DIR/chipdb-$DEVICE.bin"
rm -f "$WORK/chipdb-$DEVICE.bba"
echo "done: $OUT_DIR/chipdb-$DEVICE.bin"
