#!/usr/bin/env python3
from __future__ import annotations

import argparse
import json
from pathlib import Path


KEY_METRICS = ("wall_time", "cpu_cycles", "instructions", "cache_misses", "branch_misses")


def load(path: Path) -> dict:
    return json.loads(path.read_text(encoding="utf-8"))


def benchmarks_by_label(data: dict) -> dict[str, dict]:
    return {entry.get("id", entry["label"]): entry for entry in data.get("poop_parsed", [])}


def normalized_metric(benchmark: dict, metric: str) -> float | None:
    metric_entry = benchmark.get("metrics", {}).get(metric)
    if not metric_entry:
        return None
    return metric_entry.get("mean_sigma", {}).get("mean", {}).get("normalized")


def main() -> int:
    parser = argparse.ArgumentParser(description="Compare two fastdu benchmark JSON files")
    parser.add_argument("baseline", type=Path)
    parser.add_argument("candidate", type=Path)
    args = parser.parse_args()

    baseline = benchmarks_by_label(load(args.baseline))
    candidate = benchmarks_by_label(load(args.candidate))

    for label, base_entry in baseline.items():
        cand_entry = candidate.get(label)
        if cand_entry is None:
            print(f"{label}: missing from candidate")
            continue

        print(label)
        for metric in KEY_METRICS:
            base_value = normalized_metric(base_entry, metric)
            cand_value = normalized_metric(cand_entry, metric)
            if base_value is None or cand_value is None:
                print(f"  {metric}: unavailable")
                continue

            delta_pct = ((cand_value - base_value) / base_value) * 100.0 if base_value else 0.0
            direction = "better" if delta_pct < 0 else "worse" if delta_pct > 0 else "same"
            print(f"  {metric}: {delta_pct:+.2f}% ({direction})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
