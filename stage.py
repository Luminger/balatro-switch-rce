#!/usr/bin/env python3
"""Stage a module tree into the running launcher's main VM.

    python3 stage.py <host> payloads/fs                     # a whole tree
    python3 stage.py <host> payloads/fs/stats.lua           # one file
    python3 stage.py <host> payloads/fs --target worker      # into the RPC worker
    python3 stage.py <host> payloads/fs --list               # show, send nothing

Research payloads are not shipped in the save. They are pushed when wanted
and they are gone when the title restarts, which is the point: nothing that
only matters during an investigation should be able to break a boot.

WHICH VM. Both can run this code: a worker makes native calls for all its
socket I/O, and a service session, frames and threads all work from a worker
thread - measured, not assumed. The difference is what else is in the state
and what the work competes with.

  main    what `rpc.py --payload` runs on. Has love.graphics, the console
          and the save's package.path. Blocks the frame loop while it runs.
  worker  its own Lua state on its own thread. Nothing it does stalls the
          console, and a wedged main thread does not take it down - which
          is what long or timing-sensitive work wants.

`rpc.py --file --as` also stages into the worker, but as one module at a
time and without clearing package.loaded, so it silently does nothing when
the module has already been required.

A module's name is its path under the staged root with slashes turned into
dots, so `payloads/fs/race/lib/plan.lua` becomes `fs.race.lib.plan` and the
tree's own `require("fs.race.lib.plan")` resolves unchanged.
"""
from __future__ import annotations

import argparse
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent / "clients" / "python"))
from loverce_rpc import LauncherClient, RpcError

HERE = Path(__file__).resolve().parent


def module_name(path: Path, root: Path, prefix: str) -> str:
    """The require() name a staged file answers to."""
    relative = path.relative_to(root).with_suffix("")
    parts = list(relative.parts)
    if parts and parts[-1] == "init":
        parts.pop()
    name = ".".join(parts)
    if prefix:
        name = f"{prefix}.{name}" if name else prefix
    if not name:
        raise SystemExit(f"{path}: cannot derive a module name; pass --prefix")
    return name


def plan(target: Path, prefix: str) -> list[tuple[str, Path]]:
    """Every module to stage, dependencies first.

    Shallower paths go first so a package's own modules are installed before
    anything that requires them at load time.
    """
    if target.is_file():
        # For one file the prefix IS the module name: staging a single
        # module to replace a named one is the common case, and appending
        # the stem to it would name something nothing requires.
        return [(prefix or target.stem, target)]
    if not target.is_dir():
        raise SystemExit(f"{target}: not a file or directory")
    root = target.parent
    files = sorted(target.rglob("*.lua"),
                   key=lambda p: (len(p.relative_to(root).parts), str(p)))
    if not files:
        raise SystemExit(f"{target}: no Lua files")
    return [(module_name(f, root, prefix), f) for f in files]


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("host")
    ap.add_argument("source", type=Path, help="a Lua file or a directory of them")
    ap.add_argument("-p", "--port", type=int, default=9026)
    ap.add_argument("--prefix", default="",
                    help="module-name prefix; the default is the path itself")
    ap.add_argument("--target", choices=("main", "worker"), default="main",
                    help="which Lua state to stage into; default main")
    ap.add_argument("--list", action="store_true",
                    help="print what would be staged and exit")
    args = ap.parse_args()

    items = plan(args.source, args.prefix)
    total = sum(path.stat().st_size for _, path in items)
    print(f"{len(items)} module(s), {total} bytes")
    if args.list:
        for name, path in items:
            print(f"  {name:48} {path}")
        return 0

    with LauncherClient(args.host, args.port, 300) as client:
        build = client.attest().get("build", "?")
        print(f"console build {build}")
        for name, path in items:
            client.stage_module(name, path.read_text(), target=args.target)
            print(f"  staged {name:46} {path.stat().st_size:7d} B")
    print(f"\nstaged into the {args.target} VM; gone when the title restarts")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except RpcError as e:
        print(f"rpc error: {e}", file=sys.stderr)
        sys.exit(2)
