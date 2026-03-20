#!/usr/bin/env python3
from __future__ import annotations

import argparse
import json
from pathlib import Path
import subprocess
import sys
import tempfile


def run(command: list[str]) -> subprocess.CompletedProcess[str]:
    return subprocess.run(command, check=False, capture_output=True, text=True)


def parse_first_column(output: str) -> int:
    for line in output.splitlines():
        line = line.strip()
        if not line:
            continue
        return int(line.split()[0])
    raise ValueError("no output to parse")


def sorted_nonempty_lines(output: str) -> list[str]:
    return sorted(line.strip() for line in output.splitlines() if line.strip())


def check_case(binary: str, case_path: Path, threads: int) -> dict[str, object]:
    du_run = run(["du", "-s", "-B1", str(case_path)])
    if du_run.returncode != 0:
        raise RuntimeError(f"du failed for {case_path}: {du_run.stderr.strip()}")

    fast_single = run([binary, "--bytes", "-uuu", "--threads", "1", str(case_path)])
    fast_parallel = run([binary, "--bytes", "-uuu", "--threads", str(threads), str(case_path)])
    if fast_single.returncode != 0 or fast_parallel.returncode != 0:
        raise RuntimeError(
            f"fastdu failed for {case_path}: "
            f"{fast_single.stderr.strip() or fast_parallel.stderr.strip()}"
        )

    du_bytes = parse_first_column(du_run.stdout)
    fast_single_bytes = parse_first_column(fast_single.stdout)
    fast_parallel_bytes = parse_first_column(fast_parallel.stdout)
    if du_bytes != fast_single_bytes or du_bytes != fast_parallel_bytes:
        raise AssertionError(
            f"du mismatch for {case_path}: du={du_bytes} fastdu1={fast_single_bytes} fastduN={fast_parallel_bytes}"
        )

    default_run = run([binary, "--bytes", str(case_path)])
    include_vcs_run = run([binary, "--bytes", "-u", str(case_path)])
    include_hidden_run = run([binary, "--bytes", "-uu", str(case_path)])
    if default_run.returncode or include_vcs_run.returncode or include_hidden_run.returncode:
        raise RuntimeError(f"filtered mode failed for {case_path}")

    default_bytes = parse_first_column(default_run.stdout)
    include_vcs_bytes = parse_first_column(include_vcs_run.stdout)
    include_hidden_bytes = parse_first_column(include_hidden_run.stdout)

    if not (default_bytes <= include_vcs_bytes <= include_hidden_bytes <= fast_single_bytes):
        raise AssertionError(
            f"filter monotonicity failed for {case_path}: "
            f"default={default_bytes} u={include_vcs_bytes} uu={include_hidden_bytes} uuu={fast_single_bytes}"
        )
    if include_hidden_bytes != fast_single_bytes:
        raise AssertionError(f"-uu and -uuu should match in v1 for {case_path}")

    depth_du = run(["du", "-d", "1", "-B1", str(case_path)])
    depth_fast = run([binary, "--bytes", "-uuu", "--threads", str(threads), "--max-depth", "1", str(case_path)])
    if depth_du.returncode != 0 or depth_fast.returncode != 0:
        raise RuntimeError(f"max-depth check failed for {case_path}")

    du_depth_lines = sorted_nonempty_lines(depth_du.stdout)
    fast_depth_lines = sorted_nonempty_lines(depth_fast.stdout)
    if du_depth_lines != fast_depth_lines:
        raise AssertionError(
            f"max-depth mismatch for {case_path}:\n"
            f"du={du_depth_lines}\n"
            f"fastdu={fast_depth_lines}"
        )

    return {
        "case": case_path.name,
        "du_bytes": du_bytes,
        "fastdu_single_bytes": fast_single_bytes,
        "fastdu_parallel_bytes": fast_parallel_bytes,
        "default_bytes": default_bytes,
        "u_bytes": include_vcs_bytes,
        "uu_bytes": include_hidden_bytes,
        "max_depth_1_entries": len(du_depth_lines),
    }


def main() -> int:
    parser = argparse.ArgumentParser(description="Differential checks for fastdu")
    parser.add_argument("--binary", required=True, help="path to fastdu binary")
    parser.add_argument("--threads", type=int, default=4, help="thread count for the parallel check")
    args = parser.parse_args()

    script_dir = Path(__file__).resolve().parent
    generator = script_dir / "generate_fixture.py"

    with tempfile.TemporaryDirectory(prefix="fastdu-du-diff-") as temp_dir:
        dataset_root = Path(temp_dir)
        subprocess.run([sys.executable, str(generator), str(dataset_root)], check=True)

        summary = [
            check_case(args.binary, dataset_root / case_name, args.threads)
            for case_name in ("basic", "deep", "wide", "links")
        ]

    print(json.dumps({"status": "ok", "cases": summary}, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
