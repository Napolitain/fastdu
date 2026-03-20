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


def check_case(binary: str, case_path: Path, threads: int) -> dict[str, object]:
    du_run = run(["du", "-sk", str(case_path)])
    if du_run.returncode != 0:
        raise RuntimeError(f"du failed for {case_path}: {du_run.stderr.strip()}")

    fast_single = run([binary, "-uuu", "--threads", "1", str(case_path)])
    fast_parallel = run([binary, "-uuu", "--threads", str(threads), str(case_path)])
    if fast_single.returncode != 0 or fast_parallel.returncode != 0:
        raise RuntimeError(
            f"fastdu failed for {case_path}: "
            f"{fast_single.stderr.strip() or fast_parallel.stderr.strip()}"
        )

    du_kib = parse_first_column(du_run.stdout)
    fast_single_kib = parse_first_column(fast_single.stdout)
    fast_parallel_kib = parse_first_column(fast_parallel.stdout)
    if du_kib != fast_single_kib or du_kib != fast_parallel_kib:
        raise AssertionError(
            f"du mismatch for {case_path}: du={du_kib} fastdu1={fast_single_kib} fastduN={fast_parallel_kib}"
        )

    default_run = run([binary, str(case_path)])
    include_vcs_run = run([binary, "-u", str(case_path)])
    include_hidden_run = run([binary, "-uu", str(case_path)])
    if default_run.returncode or include_vcs_run.returncode or include_hidden_run.returncode:
        raise RuntimeError(f"filtered mode failed for {case_path}")

    default_kib = parse_first_column(default_run.stdout)
    include_vcs_kib = parse_first_column(include_vcs_run.stdout)
    include_hidden_kib = parse_first_column(include_hidden_run.stdout)

    if not (default_kib <= include_vcs_kib <= include_hidden_kib <= fast_single_kib):
        raise AssertionError(
            f"filter monotonicity failed for {case_path}: "
            f"default={default_kib} u={include_vcs_kib} uu={include_hidden_kib} uuu={fast_single_kib}"
        )
    if include_hidden_kib != fast_single_kib:
        raise AssertionError(f"-uu and -uuu should match in v1 for {case_path}")

    return {
        "case": case_path.name,
        "du_kib": du_kib,
        "fastdu_single_kib": fast_single_kib,
        "fastdu_parallel_kib": fast_parallel_kib,
        "default_kib": default_kib,
        "u_kib": include_vcs_kib,
        "uu_kib": include_hidden_kib,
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
