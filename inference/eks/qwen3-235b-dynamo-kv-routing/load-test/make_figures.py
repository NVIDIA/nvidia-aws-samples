#!/usr/bin/env python3
# SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0
"""Chart for this sample's README.

Run from this sample's folder (needs matplotlib):  python3 load-test/make_figures.py
Reads results/<label>/<config>/aggregate/ (means and 95% confidence intervals).
Writes figures/long-prefix-summary.png.
"""
import json
from pathlib import Path

import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt

HERE = Path(__file__).resolve().parent
RESULTS = HERE.parent / "results"
FIGURES = HERE.parent / "figures"

# Fixed categorical slots (validated all-pairs): color follows the setting in every chart.
SETTINGS = [  # label, display name, color
    ("qwen3-235b-vllm-4x-rr", "vLLM", "#f47230"),
    ("qwen3-235b-agg-4x-rr", "Dynamo, round robin", "#00b894"),
    ("qwen3-235b-agg-4x-kv", "Dynamo, KV router", "#257de0"),
]
TEXT, TEXT2, GRID, AXIS = "#191919", "#666666", "#e7e7e7", "#c2c2c2"

plt.rcParams.update({
    "font.size": 10, "axes.edgecolor": AXIS, "axes.labelcolor": TEXT2, "xtick.color": TEXT2, "ytick.color": TEXT2,
    "axes.spines.top": False, "axes.spines.right": False, "axes.grid": True, "axes.axisbelow": True,
    "grid.color": GRID, "grid.linewidth": 0.8, "figure.facecolor": "white", "axes.facecolor": "white",
})


def aggregate(label, config, point=None):
    d = RESULTS / label / config / "aggregate"
    d = d / point if point else d
    return json.loads((d / "profile_export_aiperf_aggregate.json").read_text())["metrics"]


def long_prefix_summary():
    panels = [("request_throughput_avg", "Requests/s", "higher is better", "{:.2f}"),
              ("time_to_first_token_p50", "TTFT p50 (ms)", "lower is better", "{:,.0f}"),
              ("inter_token_latency_avg", "Inter-token latency avg (ms)", "lower is better", "{:.1f}")]
    fig, axes = plt.subplots(1, 3, figsize=(11, 3.8))
    for ax, (key, title, hint, fmt) in zip(axes, panels):
        for i, (label, name, color) in enumerate(SETTINGS):
            m = aggregate(label, "long-prefix")[key]
            err = [[m["mean"] - m["ci_low"]], [m["ci_high"] - m["mean"]]]
            ax.bar(i, m["mean"], width=0.62, color=color, edgecolor="white", linewidth=2)
            ax.errorbar(i, m["mean"], yerr=err, color=TEXT2, capsize=3, linewidth=1)
            ax.text(i, m["ci_high"], fmt.format(m["mean"]), ha="center", va="bottom", color=TEXT, fontsize=9,
                    fontweight="bold" if label.endswith("-kv") else "normal")
        ax.set_xticks(range(len(SETTINGS)), [n.replace(", ", ",\n") for _, n, _ in SETTINGS])
        ax.tick_params(axis="x", length=0)
        ax.grid(axis="x", visible=False)
        ax.set_title(title, loc="left", color=TEXT, fontsize=10, fontweight="bold", pad=16)
        ax.text(0, 1.02, hint, transform=ax.transAxes, color=TEXT2, fontsize=8.5)
        ax.margins(y=0.15)
    fig.suptitle("long-prefix: 128 shared 8k-token prefixes, concurrency 32 (mean of 3 runs, 95% CI)",
                 x=0.01, ha="left", color=TEXT, fontsize=11)
    fig.tight_layout()
    fig.savefig(FIGURES / "long-prefix-summary.png", dpi=150)


if __name__ == "__main__":
    long_prefix_summary()
