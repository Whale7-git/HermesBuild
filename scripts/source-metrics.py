#!/usr/bin/env python3
"""Report production Swift size against the V10 baseline."""

from __future__ import annotations

import json
import pathlib
import subprocess


ROOT = pathlib.Path(__file__).resolve().parent.parent
SOURCE_ROOT = pathlib.Path("Sources/HermesShell")
BASELINE = "b6eb409a58641717b756fe23e92864f446b58b46"


def git(*args: str) -> str:
    return subprocess.check_output(
        ["git", *args], cwd=ROOT, text=True, encoding="utf-8", errors="replace"
    )


def files_at(ref: str) -> list[str]:
    return [
        path
        for path in git("ls-tree", "-r", "--name-only", ref, "--", str(SOURCE_ROOT)).splitlines()
        if path.endswith(".swift")
    ]


def count_lines(ref: str, paths: list[str]) -> dict[str, int]:
    total = 0
    nonblank = 0
    approximateCode = 0
    for path in paths:
        data = git("show", f"{ref}:{path}").replace("\r\n", "\n")
        lines = data.splitlines()
        total += len(lines)
        nonblank += sum(1 for line in lines if line.strip())
        approximateCode += sum(
            1
            for line in lines
            if line.strip()
            and not line.strip().startswith(("//", "/*", "*", "*/"))
        )
    return {
        "files": len(paths),
        "lines": total,
        "nonblank": nonblank,
        "approximateCode": approximateCode,
    }


def main() -> None:
    baselinePaths = files_at(BASELINE)
    currentPaths = files_at("HEAD")
    baseline = count_lines(BASELINE, baselinePaths)
    current = count_lines("HEAD", currentPaths)
    reduction = baseline["lines"] - current["lines"]
    ratio = reduction / baseline["lines"] if baseline["lines"] else 0
    print(
        json.dumps(
            {
                "baseline": {"ref": BASELINE, **baseline},
                "current": {"ref": "HEAD", **current},
                "lineReduction": reduction,
                "lineReductionRatio": ratio,
            },
            indent=2,
            sort_keys=True,
        )
    )


if __name__ == "__main__":
    main()
