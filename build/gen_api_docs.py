#!/usr/bin/env python3
"""Generate docs/LAUNCHER-API.md from the launcher sources.

The reference section is extracted from the source itself - the signature,
the leading comment and the LuaLS @param/@return annotations of a curated
set of PUBLIC symbols - so it cannot drift from the code. The framing prose
(how a payload is written and pushed, how to reach the API over RPC) is
authored here. `--check` regenerates in memory and fails if the file on
disk is stale, so the gate catches an un-regenerated edit.

This documents what a payload and an RPC `eval` can use, not the launcher's
internals. Add a symbol to MANIFEST to document it; it must carry its
@param/@return contract, which `build/check_typed_lua.sh` already requires.
"""
from __future__ import annotations

import argparse
from pathlib import Path
import re
import sys

ROOT = Path(__file__).resolve().parent.parent
OUT = ROOT / "docs" / "LAUNCHER-API.md"

# Each section: a title, intro prose, a source file, and the public symbols
# to lift from it, in the order they should appear.
MANIFEST = [
    {
        "title": "Logging",
        "module": "launcher.log",
        "file": "src/lua/launcher/log.lua",
        "display": "log.",
        "intro": (
            "`launcher.log` is reachable from a payload as `ctx.log` and from an "
            "RPC `eval` as `require(\"launcher.log\")`. Every line is stamped, shown "
            "on the console and - unless save logging is switched off - appended to "
            "the save. **To stop every save write** (the event log, the phase "
            "breadcrumb and the stage trail), call `log.set_file_logging(false)`; it "
            "is on by default. The screen and the worker console channel are never "
            "affected by the switch."
        ),
        "symbols": ["set_file_logging", "file_logging", "set_display", "info",
                    "warn", "error", "success", "stage", "phase", "try"],
    },
    {
        "title": "Following the log",
        "module": "launcher.log_stream",
        "file": "src/lua/launcher/log_stream.lua",
        "display": "log_stream.",
        "intro": (
            "**A payload does not need a status channel of its own: it logs.** "
            "Every line logged through `launcher.log`, in any Lua state, is "
            "handed by that state to the one that serves RPC, which writes it to "
            "every connection that subscribed (`loverce logs`, "
            "`LauncherClient.follow_logs()`, `log.subscribe` in "
            "`docs/rpc-protocol.md`). Nobody polls, and the path does not go "
            "through the main thread: what a worker or a payload's own thread "
            "logs reaches a follower while main is busy, and after main has "
            "wedged. Lines are numbered where they are published, in one "
            "sequence across all states, so a reader can always tell \"nothing "
            "new\" from \"I missed some\". With nobody draining - a title whose RPC "
            "worker never came up - the newest `log_stream.max` lines are kept. "
            "The functions below are what `launcher.log` and the server use; a "
            "payload calls `log.info` and the rest."
        ),
        "symbols": ["publish", "drain", "count", "set_epoch", "epoch", "clear"],
    },
    {
        "title": "Time",
        "module": "launcher.log",
        "file": "src/lua/launcher/log.lua",
        "display": "log.",
        "intro": (
            "The launcher keeps one clock and it behaves the same on every "
            "supported title, in the main state and in a worker. **Uptime** is "
            "`love.timer`, counted from the launcher's boot; a log line is "
            "captured in it. **Wall time** is uptime plus one reading of the SDK's "
            "clock, and is what a log line prints once that reading exists "
            "(`+HH:MM:SS.mmm` uptime before, `HH:MM:SS.mmm` UTC after). libc's "
            "clock is not used: it is the real clock on one SDK and seconds since "
            "boot on the others. For the same reason the launcher answers Lua's "
            "own clock functions itself: `os.time()` is the wall clock in whole "
            "seconds (seconds since boot until it is known), `os.date()` formats "
            "it, and `os.clock()` is uptime rather than CPU time. `love.timer` "
            "(`getTime`, `getDelta`, `getFPS`, `sleep`) needs no help and can be "
            "used directly; a worker loads it with `require(\"love.timer\")`."
        ),
        "symbols": ["uptime", "wall", "timestamp"],
    },
    {
        "title": "Native calls (love.ffi)",
        "module": "love.ffi",
        "file": "src/lua/launcher/native.lua",
        "symbol_prefix": "api.",
        "display": "love.ffi.",
        "intro": (
            "The launcher installs a native-call surface at `love.ffi` (also "
            "`ctx.launcher.call`). `declare` is the primary entry: it returns an "
            "ordinary Lua function that calls an absolute SDK address with the "
            "AAPCS64 ABI. Addresses come from the resolved image, e.g. "
            "`ctx.info.sdk_base + ctx.info.off.memcpy`. `love.ffi` also indexes "
            "through to the real LuaJIT `ffi` for casts, reads and `cdef`."
        ),
        "symbols": ["declare", "invoke", "describe", "metatype", "u64_eq",
                    "u64_is_zero", "native_ready"],
    },
    {
        "title": "Payloads",
        "module": "launcher.payload",
        "file": "src/lua/launcher/payload.lua",
        "intro": (
            "A payload is a Lua file that returns `{payload=<name>, summary=<text>, "
            "run=function(ctx, args) ... end}`. `run` returns a value to send back, "
            "or `nil` plus a reason. It is pushed and run over RPC, e.g. "
            "`loverce run <ip> --payload mything.lua`. A payload can also be a "
            "directory with a `main.lua`: that file runs, and every other Lua file "
            "in the directory is loaded first as a module under the directory's "
            "name (`lib/util.lua` in `survey/` is `survey.lib.util`); see "
            "`payloads/README.md`. The `ctx` it is "
            "handed is described below; every field may be nil, because the console "
            "serves RPC even when the running image was not recognised."
        ),
        "symbols": [],
        "classes": ["launcher.payload.spec", "launcher.payload.context"],
    },
]

COMMENT = re.compile(r"^\s*--(?!-@)\s?(.*)$")
ANNOT = re.compile(r"^\s*---@(param|return)\s+(.*)$")
FIELD = re.compile(r"^\s*---@field\s+(\S+)\s+(.*)$")


def _lift(lines: list[str], symbol: str) -> dict:
    """Signature, description and @param/@return for `function <symbol>(`."""
    pat = re.compile(r"^\s*function\s+" + re.escape(symbol) + r"\s*\(([^)]*)\)")
    for i, line in enumerate(lines):
        m = pat.match(line)
        if not m:
            continue
        params = m.group(1).strip()
        desc, annos = [], []
        j = i - 1
        block: list[str] = []
        while j >= 0 and (lines[j].lstrip().startswith("--")):
            block.append(lines[j])
            j -= 1
        for raw in reversed(block):
            a = ANNOT.match(raw)
            if a:
                annos.append((a.group(1), a.group(2).strip()))
                continue
            c = COMMENT.match(raw)
            if c is not None:
                desc.append(c.group(1).rstrip())
        # Trim leading/trailing blank description lines.
        while desc and not desc[0]:
            desc.pop(0)
        while desc and not desc[-1]:
            desc.pop()
        return {"signature": f"{symbol}({params})", "desc": desc, "annos": annos}
    raise SystemExit(f"gen_api_docs: symbol not found: {symbol}")


def _lift_class(lines: list[str], name: str) -> list[tuple[str, str]]:
    """The ---@field entries of a ---@class, in order."""
    out, active = [], False
    for line in lines:
        s = line.strip()
        if s.startswith("---@class " + name):
            active = True
            continue
        if active:
            f = FIELD.match(line)
            if f:
                out.append((f.group(1), f.group(2).strip()))
            elif not s.startswith("---@"):
                break
    return out


def _render_symbol(entry: dict, info: dict) -> list[str]:
    md = [f"#### `{info['signature']}`", ""]
    if info["desc"]:
        md.append(" ".join(x for x in info["desc"] if x))
        md.append("")
    for kind, text in info["annos"]:
        md.append(f"- **{kind}** {text}")
    if info["annos"]:
        md.append("")
    return md


def render() -> str:
    md = [
        "# Launcher API",
        "",
        "> Generated by `build/gen_api_docs.py` from the launcher sources. Do not",
        "> edit by hand; run the generator. `--check` fails if this file is stale.",
        "",
        "The shared launcher exposes a small, stable surface to payloads and to",
        "RPC `eval`. This file is the reference for that surface. The RPC *wire*",
        "protocol (methods, framing, error codes, eval targets) is documented in",
        "[rpc-protocol.md](rpc-protocol.md); the methods are summarised at the end.",
        "",
    ]
    for section in MANIFEST:
        lines = (ROOT / section["file"]).read_text().splitlines()
        md.append(f"## {section['title']}")
        md.append("")
        md.append(section["intro"])
        md.append("")
        for cls in section.get("classes", []):
            fields = _lift_class(lines, cls)
            md.append(f"**`{cls}`**")
            md.append("")
            for fname, ftext in fields:
                md.append(f"- `{fname}` — {ftext}")
            md.append("")
        prefix = section.get("symbol_prefix", "M.")
        display = section.get("display", "")
        for sym in section["symbols"]:
            info = _lift(lines, prefix + sym)
            info["signature"] = display + sym + info["signature"][len(prefix + sym):]
            md += _render_symbol(section, info)
    md += [
        "## RPC methods",
        "",
        "Reach these with `loverce`, or from Python with `clients/python/loverce_rpc.py`, on TCP 9026. See",
        "[rpc-protocol.md](rpc-protocol.md) for params, results, error codes and",
        "the `host`/`worker`/`main` eval targets.",
        "",
        "- `ping` — liveness and counters: `{protocol, host, forwards, seq, handled, clients, uptime}`.",
        "- `eval` — run a Lua chunk and return its marshalled value: `{chunk, quota?, target?, timeout?}`.",
        "- `load` — register a module with reload semantics: `{name, source}` → `{loaded, digest}`.",
        "- `journal` — replay recorded requests after a sequence number: `{after_seq}`.",
        "- `attest` — the launcher's own identity snapshot (build, image, serving state).",
        "",
        "`eval` is how a payload file is pushed and run (`loverce run <ip> --payload",
        "x.lua`), and how an operator flips a switch live, e.g. "
        "`require(\"launcher.log\").set_file_logging(false)`.",
        "",
        "There is no `love.event.quit` in any launcher state, and pushing a `quit` "
        "event raises an error: quitting from Lua has always crashed the title on "
        "hardware. The title is closed from the HOME menu.",
        "",
    ]
    return "\n".join(md) + "\n"


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true",
                        help="fail if docs/LAUNCHER-API.md is stale")
    args = parser.parse_args()
    generated = render()
    if args.check:
        current = OUT.read_text() if OUT.is_file() else ""
        if current != generated:
            print("docs/LAUNCHER-API.md is stale; run build/gen_api_docs.py")
            return 1
        print("docs/LAUNCHER-API.md is up to date")
        return 0
    OUT.write_text(generated)
    print(f"wrote {OUT.relative_to(ROOT)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
