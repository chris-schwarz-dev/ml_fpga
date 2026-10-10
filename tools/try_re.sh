#!/usr/bin/env bash
# tools/try_re.sh <build_dir> <MHz> <cpb>: repll + program + batch check. Prints one summary line.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
dir="$1"; f="$2"; cpb="$3"
OSS_CAD="${OSS_CAD:-$HOME/Downloads/oss-cad-suite}"; export PATH="$OSS_CAD/bin:$OSS_CAD/lib:$PATH"
"$ROOT/tools/repll.sh" "$dir" "$f" "$cpb" > /dev/null
openFPGALoader -b tangnano20k "$(cygpath -m "$dir/re$f.fs")" > /dev/null 2>&1
sleep 2
out=$(python "$ROOT/tools/board.py" batch --port "${PORT:-COM4}" --num-images 8 --labels "$ROOT/rtl/generated/labels.hex" --clk-mhz "$f" --baud $(( f*1000000/cpb )) 2>&1)
ok=$(echo "$out" | grep -c " ok$"); thr=$(echo "$out" | grep -o "(.* images/s" )
echo "$dir @ ${f} MHz: $ok/8 ok  $thr  $(echo "$out" | grep -E 'Error|timed|got ' | head -1)"
