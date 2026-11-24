#!/usr/bin/env python3
"""Inventory LuaLS function contracts in live sources, excluding archived runs.

This is a line-oriented migration gate, not a parser or a type checker:
comments/string literals can confuse it. LuaLS is the actual type checker for
fully migrated modules (tools/check_typed_lua.sh). --enforce-new prevents
*additional* untyped declarations relative to the explicit legacy debt file;
--require-complete correctly fails until that debt reaches zero.
"""

from __future__ import annotations

import argparse
from collections import Counter
import json
from pathlib import Path
import re

# Directories whose Lua is not launcher source: historical run records, the
# host-only type stubs (which declare no functions), exploit research that is
# not shipped, and test/hardware - manual reproducers pushed to a console by
# hand, pinned to one image's offsets, which no automated gate can run.
EXCLUDED = {".git", "runs", "types", "f0283", "hardware"}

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
    """Report coverage; optionally enforce the baseline or require full typing."""
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--require-complete", action="store_true")
    parser.add_argument("--enforce-new", action="store_true")
    parser.add_argument("--write-baseline", action="store_true")
    args = parser.parse_args()
    root = Path(__file__).resolve().parent.parent
    baseline = root / "tools" / "lua_untyped_baseline.json"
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
    if args.write_baseline:
        baseline.write_text(json.dumps({"description":
            "Unannotated live-source function debt; archived runs excluded. "
            "Remove entries as each module becomes fully typed.",
            "untyped": sorted(debt)}, indent=2) + "\n")
        print(f"Baseline written: {baseline}")
    if args.enforce_new:
        if not baseline.is_file():
            print("Missing legacy baseline; refusing to skip new declarations.")
            return 1
        legacy = set(json.loads(baseline.read_text())["untyped"])
        added = sorted(set(debt) - legacy)
        if added:
            print(f"NEW untyped functions ({len(added)}), first 20:")
            for key in added[:20]:
                print(f"  {key}")
            return 1
        print("No new untyped function signatures beyond the explicit debt.")
    if args.require_complete and debt:
        print("Coverage is incomplete; do not claim strictly typed repo-wide.")
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
