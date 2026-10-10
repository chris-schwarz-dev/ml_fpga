#!/usr/bin/env bash
# Run every testbench in rtl/sim with Icarus and report PASS/FAIL per bench.
# Usage (Git Bash, from anywhere): rtl/sim/run_tests.sh [name ...]
#   e.g. rtl/sim/run_tests.sh              all benches
#        rtl/sim/run_tests.sh top cmd_ctrl only top_tb and cmd_ctrl_tb
#        rtl/sim/run_tests.sh trained   top_tb on the compiler's output in
#                                       rtl/generated (python -m mnist_fpga.compile);
#                                       also run by default when that exists
# Needs OSS CAD Suite (OSS_CAD overrides its location). Build outputs go to
# build/sim/ (gitignored). Exit code = number of failing benches.

set -u
OSS_CAD="${OSS_CAD:-/c/Users/Chris/Downloads/oss-cad-suite}"
export PATH="$OSS_CAD/bin:$OSS_CAD/lib:$PATH"

SIM_DIR="$(cd "$(dirname "$0")" && pwd)"
OUT="$SIM_DIR/../../build/sim"
mkdir -p "$OUT"
cd "$SIM_DIR"                   # $readmemh paths are relative to rtl/sim
S=../src

declare -A FILES=(
  [relu]="$S/relu.v"
  [sat_shift]="$S/sat_shift.v"
  [neuron]="$S/neuron.v $S/mult_reg.v $S/sat_shift.v"
  [weight_bram]="$S/weight_bram.v"
  [image_bram]="$S/image_bram.v $S/weight_bram.v"
  [layer]="$S/layer_ctrl.v $S/neuron_pool.v $S/neuron.v $S/mult_reg.v $S/sat_shift.v $S/relu.v $S/weight_bram.v"
  [argmax]="$S/argmax.v"
  [network]="$S/network.v $S/layer_ctrl.v $S/neuron_pool.v $S/neuron.v $S/mult_reg.v $S/sat_shift.v $S/relu.v $S/weight_bram.v $S/argmax.v"
  [uart_tx]="$S/uart_tx.v"
  [uart_rx]="$S/uart_rx.v $S/uart_tx.v"
  [cycle_counter]="$S/cycle_counter.v"
  [result_buffer]="$S/result_buffer.v $S/weight_bram.v $S/cycle_counter.v"
  [sequencer]="$S/sequencer.v"
  [dump_ctrl]="$S/dump_ctrl.v $S/uart_tx.v"
  [cmd_ctrl]="$S/cmd_ctrl.v"
  [clk_reset_gen]="$S/clk_reset_gen.v"
  [top]="$S/mnist_accelerator.v $S/cmd_ctrl.v $S/clk_reset_gen.v $S/uart_rx.v $S/uart_tx.v $S/sequencer.v $S/image_bram.v $S/weight_bram.v $S/network.v $S/layer_ctrl.v $S/neuron_pool.v $S/neuron.v $S/mult_reg.v $S/sat_shift.v $S/relu.v $S/argmax.v $S/cycle_counter.v $S/result_buffer.v $S/dump_ctrl.v"
)
ORDER="relu sat_shift neuron weight_bram image_bram layer argmax network uart_tx uart_rx cycle_counter result_buffer sequencer dump_ctrl cmd_ctrl clk_reset_gen top"

GEN="$SIM_DIR/../generated"
[ -f "$GEN/model.env" ] && ORDER="$ORDER trained"
[ $# -gt 0 ] && ORDER="$*"
fails=0
for t in $ORDER; do
    if [ "$t" = trained ]; then
        [ -f "$GEN/model.env" ] || { echo "trained: no $GEN/model.env, run python -m mnist_fpga.compile"; fails=$((fails+1)); continue; }
        # shifts of the compiled model; the bench runs in rtl/generated
        . "$GEN/model.env"
        log="$OUT/trained_tb.log"
        if ! iverilog -g2012 -DTRAINED -DSHIFT1=$SHIFT1 -DSHIFT2=$SHIFT2 -DSHIFT3=$SHIFT3 \
                -o "$OUT/trained_tb.vvp" top_tb.v ${FILES[top]} > "$log" 2>&1; then
            printf '%-14s COMPILE FAIL (%s)\n' trained "$log"; fails=$((fails+1)); continue
        fi
        (cd "$GEN" && vvp -n "$OUT/trained_tb.vvp") >> "$log" 2>&1
        if grep -q "FAIL" "$log" || ! grep -q "ALL PASS" "$log"; then
            printf '%-14s FAIL (%s)\n' trained "$log"; fails=$((fails+1))
        else
            printf '%-14s pass\n' trained
        fi
        continue
    fi
    [ -n "${FILES[$t]+x}" ] || { echo "unknown bench: $t"; fails=$((fails+1)); continue; }
    log="$OUT/${t}_tb.log"
    if ! iverilog -g2012 -o "$OUT/${t}_tb.vvp" "${t}_tb.v" ${FILES[$t]} > "$log" 2>&1; then
        printf '%-14s COMPILE FAIL (%s)\n' "$t" "$log"; fails=$((fails+1)); continue
    fi
    vvp -n "$OUT/${t}_tb.vvp" >> "$log" 2>&1
    # a bench passes when it prints ALL PASS (neuron_tb: PASS lines, no FAIL)
    if grep -q "FAIL" "$log"; then
        printf '%-14s FAIL (%s)\n' "$t" "$log"; fails=$((fails+1))
    elif grep -q "ALL PASS" "$log" || { [ "$t" = neuron ] && grep -q "^PASS" "$log"; }; then
        printf '%-14s pass\n' "$t"
    else
        printf '%-14s NO RESULT (%s)\n' "$t" "$log"; fails=$((fails+1))
    fi
done
echo "$fails failing"
exit $fails
