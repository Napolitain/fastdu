#!/usr/bin/env python3
from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import platform
import re
import shlex
import subprocess
import sys
import tempfile


METRIC_LINE_RE = re.compile(
    r"^\s*(?P<metric>\w+)\s+"
    r"(?P<mean>[0-9]+(?:\.[0-9]+)?[A-Za-z]*)\s+±\s+"
    r"(?P<sigma>[0-9]+(?:\.[0-9]+)?[A-Za-z]*)\s+"
    r"(?P<min>[0-9]+(?:\.[0-9]+)?[A-Za-z]*)\s+…\s+"
    r"(?P<max>[0-9]+(?:\.[0-9]+)?[A-Za-z]*)\s+"
    r"(?P<outliers>.+?)\s{2,}(?P<delta>.+)$"
)
NUMBER_RE = re.compile(r"^([0-9]+(?:\.[0-9]+)?)([A-Za-z]+)?$")

TIME_UNITS = {
    "ns": 1e-9,
    "us": 1e-6,
    "ms": 1e-3,
    "s": 1.0,
}

SIZE_UNITS = {
    "B": 1,
    "KB": 1000,
    "MB": 1000**2,
    "GB": 1000**3,
}

COUNT_UNITS = {
    None: 1.0,
    "K": 1000.0,
    "M": 1000.0**2,
    "G": 1000.0**3,
}


def parse_scalar(text: str) -> dict[str, object]:
    text = text.strip()
    match = NUMBER_RE.fullmatch(text)
    if not match:
        return {"raw": text}

    number = float(match.group(1))
    suffix = match.group(2)

    if suffix in TIME_UNITS:
        return {"raw": text, "normalized": number * TIME_UNITS[suffix], "family": "seconds"}
    if suffix in SIZE_UNITS:
        return {"raw": text, "normalized": number * SIZE_UNITS[suffix], "family": "bytes"}
    if suffix in COUNT_UNITS:
        return {"raw": text, "normalized": number * COUNT_UNITS[suffix], "family": "count"}
    return {"raw": text}


def parse_poop_output(output: str) -> list[dict[str, object]]:
    benchmarks: list[dict[str, object]] = []
    current: dict[str, object] | None = None

    for raw_line in output.splitlines():
        line = raw_line.rstrip()
        if line.startswith("Benchmark "):
            _, command = line.split(":", 1)
            current = {
                "label": command.strip(),
                "metrics": {},
            }
            benchmarks.append(current)
            continue

        if current is None:
            continue

        stripped = line.strip()
        if not stripped or stripped.startswith("measurement"):
            continue

        match = METRIC_LINE_RE.match(line)
        if not match:
            continue

        metric = match.group("metric")
        current["metrics"][metric] = {
            "mean_sigma": {
                "raw": f"{match.group('mean')} ± {match.group('sigma')}",
                "mean": parse_scalar(match.group("mean")),
                "sigma": parse_scalar(match.group("sigma")),
            },
            "range": {
                "raw": f"{match.group('min')} … {match.group('max')}",
                "min": parse_scalar(match.group("min")),
                "max": parse_scalar(match.group("max")),
            },
            "outliers": match.group("outliers").strip(),
            "delta": match.group("delta").strip(),
        }

    return benchmarks


def run_poop(commands: list[str], duration_ms: int) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        ["poop", "--color", "never", "-d", str(duration_ms), *commands],
        check=False,
        capture_output=True,
        text=True,
    )


def run_perf(command: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        [
            "perf",
            "stat",
            "-x,",
            "-e",
            "page-faults,context-switches,cpu-migrations,task-clock",
            "sh",
            "-c",
            command,
        ],
        check=False,
        capture_output=True,
        text=True,
    )


def parse_perf_csv(stderr_text: str) -> dict[str, dict[str, object]]:
    metrics: dict[str, dict[str, object]] = {}
    for line in stderr_text.splitlines():
        parts = line.split(",")
        if len(parts) < 3:
            continue
        value = parts[0].strip()
        event = parts[2].strip()
        if not value or value == "<not supported>":
            continue
        try:
            numeric = float(value)
        except ValueError:
            continue
        metrics[event] = {"raw": value, "normalized": numeric}
    return metrics


def cpu_model() -> str:
    cpuinfo = Path("/proc/cpuinfo").read_text(encoding="utf-8", errors="replace")
    for line in cpuinfo.splitlines():
        if line.lower().startswith("model name"):
            return line.split(":", 1)[1].strip()
    return "unknown"


def filesystem_type(path: Path) -> str:
    return subprocess.check_output(["stat", "-f", "-c", "%T", str(path)], text=True).strip()


def ensure_dataset(dataset: Path | None) -> tuple[Path, tempfile.TemporaryDirectory[str] | None]:
    if dataset is not None:
        return dataset, None

    temp_dir = tempfile.TemporaryDirectory(prefix="fastdu-bench-")
    generator = Path(__file__).resolve().with_name("generate_fixture.py")
    subprocess.run([sys.executable, str(generator), temp_dir.name], check=True)
    return Path(temp_dir.name), temp_dir


def main() -> int:
    parser = argparse.ArgumentParser(description="Run fastdu benchmarks with poop + perf")
    parser.add_argument("--binary", required=True, help="path to fastdu binary")
    parser.add_argument("--dataset", type=Path, help="existing fixture root")
    parser.add_argument("--case", default="wide", choices=["basic", "deep", "wide", "links"])
    parser.add_argument("--threads", type=int, default=max(os.cpu_count() or 1, 1))
    parser.add_argument("--duration-ms", type=int, default=3000)
    parser.add_argument("--output", type=Path, help="write JSON result here")
    args = parser.parse_args()

    dataset_root, temp_dir = ensure_dataset(args.dataset)
    try:
        case_path = dataset_root / args.case
        commands = [
            {
                "id": "du",
                "shell": shlex.join(["du", "-sk", str(case_path)]),
            },
            {
                "id": "fastdu_no_filters",
                "shell": shlex.join([args.binary, "-uuu", "--threads", str(args.threads), str(case_path)]),
            },
            {
                "id": "fastdu_default",
                "shell": shlex.join([args.binary, "--threads", str(args.threads), str(case_path)]),
            },
        ]
        shell_commands = [entry["shell"] for entry in commands]

        poop_run = run_poop(shell_commands, args.duration_ms)
        if poop_run.returncode != 0:
            raise RuntimeError(f"poop failed: {poop_run.stderr.strip()}")

        parsed_poop = parse_poop_output(poop_run.stdout)
        for parsed_entry, command_spec in zip(parsed_poop, commands, strict=True):
            parsed_entry["id"] = command_spec["id"]

        perf_results = []
        for command_spec in commands:
            perf_run = run_perf(command_spec["shell"])
            perf_results.append(
                {
                    "id": command_spec["id"],
                    "command": command_spec["shell"],
                    "returncode": perf_run.returncode,
                    "stdout": perf_run.stdout,
                    "stderr": perf_run.stderr,
                    "parsed": parse_perf_csv(perf_run.stderr),
                }
            )

        result = {
            "metadata": {
                "binary": args.binary,
                "dataset_root": str(dataset_root),
                "case": args.case,
                "threads": args.threads,
                "duration_ms": args.duration_ms,
                "cpu_model": cpu_model(),
                "kernel": platform.release(),
                "filesystem_type": filesystem_type(case_path),
            },
            "commands": commands,
            "poop_raw": poop_run.stdout,
            "poop_parsed": parsed_poop,
            "perf": perf_results,
        }

        if args.output:
            args.output.parent.mkdir(parents=True, exist_ok=True)
            args.output.write_text(json.dumps(result, indent=2), encoding="utf-8")
            print(f"wrote benchmark result to {args.output}")
        else:
            print(json.dumps(result, indent=2))
    finally:
        if temp_dir is not None:
            temp_dir.cleanup()

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
