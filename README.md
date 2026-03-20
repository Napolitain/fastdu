# fastdu

`fastdu` is a Linux-first `du` replacement written in Zig.

The current implementation focuses on the architecture needed for iterative performance work:

- fd-relative traversal
- Linux-specific metadata collection via `statx`
- `getdents64` directory iteration
- subtree parallelism with work stealing
- hardlink de-duplication
- correctness checks against `du`
- benchmark automation around `poop`

## Current v1 semantics

- Linux only.
- Summary output by default, with directory reporting available through `--max-depth`.
- Default size metric is allocated disk usage based on `st_blocks`/`statx.blocks`.
- Default output unit is human-readable IEC sizes.
- `--bytes` prints allocated bytes instead.
- Symlinks are never followed.
- Hardlinked files are counted once per invocation.
- Explicit root arguments are never filtered.

## Filter levels

The default product mode intentionally differs from `du`.

- default: skip hidden entries and VCS directories
- `-u`: include VCS directories, but still skip other hidden paths
- `-uu`: include hidden paths too
- `-uuu`: explicit no-filters mode used by the differential test and benchmark harness

In v1 there is no `.gitignore` parsing yet, so `-uu` and `-uuu` currently behave the same.

## Usage

```bash
zig build run -- .
zig build run -- -u .
zig build run -- -uuu --threads 1 .
zig build run -- --max-depth 1 .
zig build run -- --bytes /var/log
```

Build steps default to `ReleaseFast`. Use `-Doptimize=Debug` only when you explicitly want a slower debug build for investigation.

## Validation

```bash
zig build test
zig build du-diff
zig build check
```

The differential suite now checks both summary totals and sorted `--max-depth 1` output against `du` in `-uuu` mode.

## Benchmarking

The benchmark harness uses `poop` for wall-clock and PMU-facing measurements, then augments the result set with `perf stat` counters that `poop` does not expose directly.

```bash
zig build bench
python3 tools/run_bench.py --binary zig-out/bin/fastdu --case wide --duration-ms 3000
python3 tools/compare_bench.py bench/baseline.json bench/latest.json
```
