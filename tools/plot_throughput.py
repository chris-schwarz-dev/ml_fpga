"""Plot measured on-board throughput per design version (docs/assets/throughput.png).

Every number is copied from docs/build_log.md; nothing is computed here except the bar lengths.
  - v1..M4: "Hardware sweep: v1 vs M1..M4" (2026-09-29), highest clock with 8/8 correct labels,
    random test weights, seed 1, images/s = 8 images x clk / on-chip batch span.
  - M4 + mult_reg: "Registered MULT9X9 (mult_reg.v)" (2026-10-10), same placement re-clocked to 99 MHz.

Usage: python tools/plot_throughput.py   (writes a light and a dark variant)
"""
from pathlib import Path

import matplotlib.pyplot as plt

ROWS = [  # (label, detail, images/s, clock MHz, image period in cycles)
    ("v1", "one layer at a time", 142_610, 72, 505),
    ("M1", "shared neuron pool", 124_783, 63, 505),
    ("M2", "double-buffered layer 1", 124_783, 63, 505),
    ("M3", "two images in flight", 174_387, 72, 400),
    ("M4", "64-lane + 16-lane pools", 322_689, 72, 202),
    ("M4 + mult_reg", "registered multiplier", 438_296, 99, 204),
]

THEMES = {
    "light": dict(surface="#fcfcfb", ink="#1a1a19", muted="#6b6a64", grid="#e4e3de", bar="#2a78d6"),
    "dark": dict(surface="#1a1a19", ink="#f0efec", muted="#a3a29a", grid="#33332f", bar="#3987e5"),
}


def plot(theme: str, out: Path) -> None:
    t = THEMES[theme]
    fig, ax = plt.subplots(figsize=(9, 4.2), dpi=150)
    fig.patch.set_facecolor(t["surface"])
    ax.set_facecolor(t["surface"])
    labels = [f"{name}\n{detail}" for name, detail, *_ in ROWS]
    values = [r[2] for r in ROWS]
    y = range(len(ROWS))[::-1]
    ax.barh(list(y), values, height=0.55, color=t["bar"])
    for yi, (_, _, v, mhz, cyc) in zip(y, ROWS):
        ax.text(v + 6_000, yi, f"{v:,} img/s   ({mhz} MHz, period {cyc} cycles)",
                va="center", fontsize=9, color=t["ink"])
    ax.set_yticks(list(y), labels, fontsize=9, color=t["ink"])
    ax.set_xlim(0, 680_000)
    ax.xaxis.set_major_formatter(lambda v, _: f"{v / 1000:.0f}k")
    ax.tick_params(axis="x", colors=t["muted"], labelsize=8)
    ax.tick_params(axis="y", length=0)
    ax.grid(axis="x", color=t["grid"], linewidth=0.8)
    ax.set_axisbelow(True)
    for side in ("top", "right", "left"):
        ax.spines[side].set_visible(False)
    ax.spines["bottom"].set_color(t["grid"])
    ax.set_title("MNIST inferences per second on the Tang Nano 20K, fastest clock with 8/8 correct",
                 loc="left", fontsize=11, color=t["ink"], pad=12)
    fig.text(0.01, 0.01, "Measured on the board with the on-chip cycle counter; source: docs/build_log.md",
             fontsize=7.5, color=t["muted"])
    fig.tight_layout(rect=(0, 0.03, 1, 1))
    fig.savefig(out, facecolor=t["surface"])
    plt.close(fig)


if __name__ == "__main__":
    assets = Path(__file__).resolve().parent.parent / "docs" / "assets"
    assets.mkdir(parents=True, exist_ok=True)
    plot("light", assets / "throughput.png")
    plot("dark", assets / "throughput_dark.png")
