#!/usr/bin/env python3
from __future__ import annotations

import argparse
from pathlib import Path
import shutil


def write_bytes(path: Path, size: int, seed: int) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    chunk = bytes(((seed + i) % 251) for i in range(4096))
    remaining = size
    with path.open("wb") as handle:
        while remaining > 0:
            part = chunk[: min(len(chunk), remaining)]
            handle.write(part)
            remaining -= len(part)


def reset_dir(path: Path) -> None:
    if path.exists():
        shutil.rmtree(path)
    path.mkdir(parents=True)


def build_basic(root: Path) -> None:
    write_bytes(root / "visible.bin", 1536, 1)
    write_bytes(root / ".hidden.bin", 2048, 2)
    write_bytes(root / "nested" / "data.bin", 3072, 3)
    write_bytes(root / ".git" / "objects" / "pack", 4096, 4)
    (root / "nested-link").symlink_to("nested")


def build_deep(root: Path) -> None:
    current = root
    for depth in range(12):
        current = current / f"level-{depth:02d}"
        current.mkdir(parents=True, exist_ok=True)
        write_bytes(current / f"payload-{depth:02d}.bin", 1024 + (depth * 137), 20 + depth)


def build_wide(root: Path) -> None:
    for idx in range(96):
        write_bytes(root / f"file-{idx:03d}.bin", 512 + (idx * 23 % 2048), 50 + idx)

    for group in range(16):
        for child in range(6):
            write_bytes(
                root / f"dir-{group:02d}" / f"child-{child:02d}.bin",
                700 + ((group * 97 + child * 31) % 4096),
                100 + group * 10 + child,
            )


def build_links(root: Path) -> None:
    base = root / "base.bin"
    write_bytes(base, 8192, 200)
    (root / "base-hardlink.bin").hardlink_to(base)
    (root / "base-symlink.bin").symlink_to("base.bin")
    write_bytes(root / ".git" / "index", 1024, 201)


def main() -> int:
    parser = argparse.ArgumentParser(description="Generate deterministic fastdu fixtures")
    parser.add_argument("output", type=Path, help="output directory")
    args = parser.parse_args()

    reset_dir(args.output)
    build_basic(args.output / "basic")
    build_deep(args.output / "deep")
    build_wide(args.output / "wide")
    build_links(args.output / "links")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
