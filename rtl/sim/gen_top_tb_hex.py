"""Image + expected-label .hex files for top_tb.v (run from rtl/sim, after
gen_network_tb_hex.py).

The weights/biases are NOT regenerated: they are parsed back from
network_tb_{w,b}{1,2,3}.hex with the documented word layout, so the expected
labels are computed independently of the generator's internal state and of
the RTL.

Writes
  top_tb_img8.hex  8 images x 196 pixels, one signed int8 pixel per line
  top_tb_img1.hex  the first of them (NUM_IMAGES=1 configuration)
  top_tb_lab8.hex  the 8 golden labels, one hex digit per line
"""
import random

LAYERS = [(196, 64, 64, True), (64, 32, 16, True), (32, 10, 10, False)]
SHIFT = 12
NIMG = 8


def s8(v):
    return v - 256 if v >= 128 else v


def s24(v):
    return v - (1 << 24) if v >= (1 << 23) else v


def load(n):
    ni, nn, wsz, relu = LAYERS[n]
    waves = (nn + wsz - 1) // wsz
    wl = [int(x, 16) for x in open(f"network_tb_w{n + 1}.hex").read().split()]
    bl = [int(x, 16) for x in open(f"network_tb_b{n + 1}.hex").read().split()]
    w = [[0] * ni for _ in range(nn)]
    b = [0] * nn
    for wave in range(waves):
        for j in range(ni):
            word = wl[wave * ni + j]
            for k in range(wsz):
                nr = wave * wsz + k
                if nr < nn:
                    w[nr][j] = s8((word >> (8 * k)) & 0xFF)
        for k in range(wsz):
            nr = wave * wsz + k
            if nr < nn:
                b[nr] = s24((bl[wave] >> (24 * k)) & 0xFFFFFF)
    return w, b


net = [load(n) for n in range(3)]


def label(x):
    for (ni, nn, wsz, relu), (w, b) in zip(LAYERS, net):
        x = [max(-128, min(127, (sum(a * c for a, c in zip(x, w[n])) + b[n]) >> SHIFT)) for n in range(nn)]
        if relu:
            x = [max(v, 0) for v in x]
    return x.index(max(x))


def make(seed):
    rng = random.Random(seed)
    imgs = [[0] * 196, [127] * 196]
    for _ in range(NIMG - 2):
        imgs.append([rng.randint(-128, 127) for _ in range(196)])
    return imgs


seed = 0
while True:
    imgs = make(seed)
    labs = [label(x) for x in imgs]
    if len(set(labs)) >= 4:
        break
    seed += 1

with open("top_tb_img8.hex", "w") as f:
    for im in imgs:
        for p in im:
            f.write(f"{p & 0xFF:02x}\n")
with open("top_tb_img1.hex", "w") as f:
    for p in imgs[0]:
        f.write(f"{p & 0xFF:02x}\n")
with open("top_tb_lab8.hex", "w") as f:
    for l in labs:
        f.write(f"{l:x}\n")
print("seed", seed, "labels", labs)
