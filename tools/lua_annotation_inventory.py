#!/usr/bin/env python3
"""Inventory LuaLS function contracts in live sources, excluding archived runs.

This is a line-oriented declaration gate, not a parser or a type checker:
comments/string literals can confuse it. LuaLS checks launcher source types
in tools/check_typed_lua.sh. --require-complete refuses ANY untyped function.
"""

from __future__ import annotations

import argparse
from collections import Counter
from pathlib import Path
import re

# Directories whose Lua is not launcher source: historical run records,
# host-only type stubs (which declare no functions), and test/hardware -
# manual reproducers pinned to one image's offsets.
EXCLUDED = {".git", ".emulator-local", ".pi", "dumps", "runs", "types", "hardware"}

NAMED = re.compile(
    r"\b(?:local\s+)?function\s+([A-Za-z_][\w.:]*)\s*\(([^)]*)\)"
    r"|\b([A-Za-z_][\w.]*)\s*=\s*function\s*\(([^)]*)\)"
)
ANONYMOUS = re.compile(r"\bfunction\s*\(([^)]*)\)")


def declarations(path: Path) -> list[tuple[int, str, str, bool, bool]]:
    """Return line, name, args, parameter coverage and return coverage."""
    lines = path.read_text(errors="replace").splitlines()
    result: list[tuple[int, str, str, bool, bool]] = []
    for index, line in enumerate(lines):
        if line.lstrip().startswith("--"):
            continue
        named = NAMED.search(line)
        anonymous = ANONYMOUS.search(line) if named is None else None
        if named is None and anonymous is None:
            continue
        if named is not None:
            name = named.group(1) or named.group(3)
            params = named.group(2) if named.group(1) else named.group(4)
        else:
            name, params = "<anonymous>", anonymous.group(1)
        previous = "\n".join(lines[max(0, index - 8):index])
        has_param = not params.strip() or "---@param" in previous
        has_return = "---@return" in previous
        result.append((index + 1, name, params, has_param, has_return))
    return result


def main() -> int:
    """Report coverage and optionally refuse any untyped declaration."""
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--require-complete", action="store_true")
    args = parser.parse_args()
    root = Path(__file__).resolve().parent.parent
    files = sorted(path for path in root.rglob("*.lua")
                   if not (set(path.relative_to(root).parts) & EXCLUDED))
    counts: Counter[str] = Counter()
    debt: list[str] = []
    by_file: Counter[str] = Counter()
    for path in files:
        name = path.relative_to(root).as_posix()
        occurrences: Counter[str] = Counter()
        for _, symbol, params, param, returned in declarations(path):
            counts["functions"] += 1
            signature = f"{symbol}({params.strip()})"
            occurrences[signature] += 1
            key = f"{name}:{signature}#{occurrences[signature]}"
            if param and returned:
                counts["covered"] += 1
            else:
                debt.append(key)
                by_file[name] += 1
    print(f"Active Lua files: {len(files)}; candidate function declarations: "
          f"{counts['functions']}; @param/@return covered: {counts['covered']}; "
          f"remaining: {len(debt)}")
    for name, total in by_file.most_common(16):
        print(f"  {total:3d} {name}")
    if args.require_complete and debt:
        print("Coverage is incomplete; do not claim strictly typed repo-wide.")
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
