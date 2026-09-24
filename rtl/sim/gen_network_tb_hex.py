"""Random weight/bias .hex files for network_tb.v (run from rtl/sim).

Layout = what layer.v / weight_bram.v expect:
  weights: one line per (wave, input j), address = wave*NUM_INPUTS + j,
           WAVE_SIZE slots of 2 hex digits, slot 0 = rightmost digits
  biases : one line per wave, WAVE_SIZE slots of 6 hex digits (ACC_WIDTH=24)
Unused slots of the final partial wave are zero padding.
Also prints how the quantised model behaves (label spread, saturation), so
the vectors are known to exercise the network and not only zeros.
"""
import random

# (NUM_INPUTS, NUM_NEURONS, WAVE_SIZE, relu, bias min, bias max)
# small biases so the image-dependent part dominates with the fixed >>12
# shift (larger biases make every image give the same label)
LAYERS = [
    (196, 64, 48, True, -(1 << 12), 1 << 12),
    (64, 32, 32, True, -(1 << 12), 1 << 12),
    (32, 10, 10, False, -(1 << 10), 1 << 10),
]
SHIFT = 12
rng = random.Random(8)


def sat(v):
    return max(-128, min(127, v >> SHIFT))


ws, bs = [], []
for ni, nn, wsz, relu, blo, bhi in LAYERS:
    w = [[rng.randint(-128, 127) for _ in range(ni)] for _ in range(nn)]
    b = [rng.randint(blo, bhi - 1) for _ in range(nn)]
    ws.append(w)
    bs.append(b)
    waves = (nn + wsz - 1) // wsz
    with open(f"network_tb_w{len(ws)}.hex", "w") as f:
        for wave in range(waves):
            for j in range(ni):
                word = 0
                for k in range(wsz):
                    n = wave * wsz + k
                    if n < nn:
                        word |= (w[n][j] & 0xFF) << (8 * k)
                f.write(f"{word:0{2 * wsz}x}\n")
    with open(f"network_tb_b{len(ws)}.hex", "w") as f:
        for wave in range(waves):
            word = 0
            for k in range(wsz):
                n = wave * wsz + k
                if n < nn:
                    word |= (b[n] & 0xFFFFFF) << (24 * k)
            f.write(f"{word:0{6 * wsz}x}\n")


def run(x):
    for (ni, nn, wsz, relu, _, _), w, b in zip(LAYERS, ws, bs):
        x = [sat(sum(xi * wi for xi, wi in zip(x, w[n])) + b[n]) for n in range(nn)]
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
