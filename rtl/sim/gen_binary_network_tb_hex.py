"""Random +-1 weight / bias files for binary_network_tb.v (run from rtl/sim).

Layout = what binary_layer.v expects:
  weights (.bw): one line per neuron, NUM_INPUTS characters of '0'/'1',
                 $readmemb'd into reg [NUM_INPUTS-1:0]. $readmemb makes
                 the LEFTMOST character the MSB (bit NUM_INPUTS-1), so
                 to get input j's sign onto bit j, the line stores input
                 NUM_INPUTS-1 first and input 0 last -- reversed from
                 this script's own weight-row order. bit=1 means -1,
                 bit=0 means +1.
  biases (.hex): one ACC_WIDTH-bit hex value per neuron, no wave packing
                 (contrast rtl_hex.py's per-wave packed bias words for
                 the serial architecture -- there's no concept of a wave
                 here, every neuron is fully parallel).
Also prints label spread / saturation, same sanity check as
gen_network_tb_hex.py -- this is an architecture test, not an accuracy
one (see docs/design.md §15.5 for the still-open real-accuracy question).

SHIFT/bias range here are NOT the real design's quantization scale --
they're picked to get label diversity out of *binary* +-1 weights.
A +-1 weight carries ~74x less signal per term than gen_network_tb_hex.py's
full-range int8 weights (E[(w*x)^2] is Var(x) instead of Var(w)*Var(x)),
so SHIFT=12 with that script's bias range (tuned for full-range weights)
saturates every image to the same label here. Smaller shift + smaller
bias range restores a usable dynamic range; binary_network_tb.v
instantiates the DUT with matching SHIFT1/2/3.
"""
import random

# (NUM_INPUTS, NUM_NEURONS, relu, bias min, bias max)
# bias ranges tuned per layer, not just copied from layer 1 -- each
# layer's weighted-sum signal shrinks a lot (layer 2/3 inputs are
# already-quantized, mostly-small activations from the layer before,
# not fresh int8 pixels), so a bias range sized for layer 1 completely
# swamps layers 2/3 and collapses every image to the same label.
LAYERS = [
    (196, 64, True, -(1 << 9), 1 << 9),
    (64, 32, True, -(1 << 6), 1 << 6),
    (32, 10, False, -(1 << 4), 1 << 4),
]
SHIFT = 6
ACC_BITS = 24
rng = random.Random(8)


def sat(v):
    return max(-128, min(127, v >> SHIFT))


ws, bs = [], []
for li, (ni, nn, relu, blo, bhi) in enumerate(LAYERS, start=1):
    w = [[rng.choice((-1, 1)) for _ in range(ni)] for _ in range(nn)]
    b = [rng.randint(blo, bhi - 1) for _ in range(nn)]
    ws.append(w)
    bs.append(b)
    with open(f"binary_network_tb_w{li}.bw", "w") as f:
        for row in w:
            f.write("".join("1" if v < 0 else "0" for v in reversed(row)) + "\n")
    with open(f"binary_network_tb_b{li}.hex", "w") as f:
        for v in b:
            f.write(f"{v & ((1 << ACC_BITS) - 1):06x}\n")


def run(x):
    for (ni, nn, relu, _, _), w, b in zip(LAYERS, ws, bs):
        x = [sat(sum(wi * xi for xi, wi in zip(x, w[n])) + b[n]) for n in range(nn)]
        if relu:
            x = [max(v, 0) for v in x]
    return x


labels, sat_hi, sat_lo = set(), 0, 0
for _ in range(300):
    x = [rng.randint(-128, 127) for _ in range(196)]
    o = run(x)
    labels.add(o.index(max(o)))
    sat_hi += o.count(127)
    sat_lo += o.count(-128)
print("labels seen:", sorted(labels), "sat hi/lo:", sat_hi, sat_lo)
