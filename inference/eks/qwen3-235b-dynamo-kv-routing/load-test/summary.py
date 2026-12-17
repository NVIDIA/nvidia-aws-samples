#!/usr/bin/env python3
# SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0
"""Markdown summary table for the README: one row per setting, key metrics as columns, at one point of one config.

Usage (from this sample's folder):
  python3 load-test/summary.py <config> [point] [label ...] [--baseline LABEL] [--results DIR]

  config     config folder name, e.g. concurrency-sweep, workload-profiles, prefix-cache, long-prefix
  point      sweep point, e.g. concurrency_128 or long-prompt (omit for single-point configs such as prefix-cache)
  label      settings to include, in this order (default: every label under --results that has the point)
  --baseline the setting deltas are computed against (default: first label)

Each cell is the mean across runs; deltas vs the baseline (percent, or a multiple when 2x or more apart) are shown in parentheses when the 95% confidence intervals do not overlap.
"""
import argparse, json, sys
from pathlib import Path

METRICS = [  # (key, header, format, higher is better)
    ("request_throughput_avg", "Req/s", "{:.2f}", True),
    ("output_token_throughput_avg", "Output tok/s", "{:,.0f}", True),
    ("time_to_first_token_avg", "TTFT avg (ms)", "{:,.0f}", False),
    ("time_to_first_token_p50", "TTFT p50 (ms)", "{:,.0f}", False),
    ("time_to_first_token_p99", "TTFT p99 (ms)", "{:,.0f}", False),
    ("inter_token_latency_avg", "ITL avg (ms)", "{:.1f}", False),
    ("inter_token_latency_p99", "ITL p99 (ms)", "{:.1f}", False),
    ("goodput_avg", "Goodput (req/s)", "{:.2f}", True),           # only shown when the config sets slos
    ("good_request_fraction_avg", "Met SLOs", "{:.0%}", True),
]


def load(results: Path, label: str, config: str, point: str | None):
    agg = results / label / config / "aggregate"
    if point:
        agg = agg / point
    f = agg / "profile_export_aiperf_aggregate.json"
    return json.loads(f.read_text())["metrics"] if f.is_file() else None


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("config")
    ap.add_argument("rest", nargs="*", help="[point] [label ...]")
    ap.add_argument("--baseline")
    ap.add_argument("--results", default="results")
    a = ap.parse_args()
    results = Path(a.results)
    if not results.is_dir():
        sys.exit(f"{results} not found: run from this sample's folder or pass --results")
    all_labels = sorted(p.name for p in results.iterdir() if (p / a.config).is_dir())
    point, labels = None, list(a.rest)
    if labels and labels[0] not in all_labels:
        point, labels = labels[0], labels[1:]
    labels = labels or [lb for lb in all_labels if load(results, lb, a.config, point)]
    data = {lb: load(results, lb, a.config, point) for lb in labels}
    missing = [lb for lb, d in data.items() if d is None]
    if missing:
        sys.exit(f"no aggregate for {a.config}/{point or ''} in: {', '.join(missing)}")
    base = a.baseline or labels[0]
    metrics = [m for m in METRICS if any(data[lb].get(m[0]) for lb in labels)]

    print("| Setting | " + " | ".join(h for _, h, _, _ in metrics) + " |")
    print("|---" * (len(metrics) + 1) + "|")
    for lb in labels:
        cells = []
        for key, _, fmt, _ in metrics:
            m, b = data[lb].get(key), data[base].get(key)
            if not m:
                cells.append("–"); continue
            cell = fmt.format(m["mean"])
            if lb != base and b and b["mean"] and m.get("ci_low") is not None and b.get("ci_low") is not None \
                    and (m["ci_low"] > b["ci_high"] or m["ci_high"] < b["ci_low"]):
                r = m["mean"] / b["mean"]
                cell += f" ({r:.1f}x)" if r >= 2 or r <= 0.5 else f" ({(r - 1) * 100:+.0f}%)"
            cells.append(cell)
        print(f"| `{lb}` | " + " | ".join(cells) + " |")


if __name__ == "__main__":
    main()
