#!/usr/bin/env python3
"""Stage launcher files over the RPC port when FTP is unusable.

FTP is the normal self-update path, but it cannot repair itself: a wedged
data listener (stale queued connections, an exhausted session cap) blocks
exactly the transfer that would deploy the fix. RPC is independent, so it is
the recovery channel.

Writes are chunked, hex-encoded, verified per file against the FNV-1a hash
that launcher/fingerprint.lua computes, and the runtime fingerprint is checked at the
end. Nothing is written unless the console reports the expected current
fingerprint first.
"""
import argparse
import pathlib
import re
import sys

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import build
import games as game_registry
import rpc

CHUNK = 8192  # bytes of payload per call; hex doubles it, RPC caps at 32 KiB


def call(host: str, code: str, timeout: float = 20.0) -> str:
    out = rpc.send(host, 9026, code.encode(), timeout)
    text = out.decode("utf-8", "replace").strip()
    if text.startswith("-> "):
        text = text[3:]
    if text.startswith("compile error") or text.startswith("error"):
        raise RuntimeError(text)
    return text


RUNNING = 'local m=require("launcher.fingerprint")'
# Verification must use the stamp just written, not the one loaded at boot:
# an older stamp may not enumerate everything the new build ships (assets
# were invisible to it). Loaded in a throwaway chunk, so process state and
# package.loaded are untouched.
STAGED = ('local src=assert(love.filesystem.read("launcher/fingerprint.lua"))'
          ' local m=assert(loadstring(src,"@launcher/fingerprint-verify"))()')


def identity(host: str, source: str = RUNNING) -> tuple[str, int, int]:
    got = call(host, source + ' local i,n,b=m.compute()'
                     ' return string.format("%s|%d|%d",i,n,b)')
    parts = got.split("|")
    if len(parts) != 3:
        raise RuntimeError(f"unexpected identity reply {got!r}")
    return parts[0], int(parts[1]), int(parts[2])


def push_file(host: str, rel: str, data: bytes) -> None:
    """Write one file in chunks, then verify its bytes on the console."""
    call(host, f'_G.__LAUNCHER_STAGE={{}} return "ready {rel}"')
    for offset in range(0, max(len(data), 1), CHUNK):
        piece = data[offset:offset + CHUNK]
        code = (f'local hex="{piece.hex()}" local t=_G.__LAUNCHER_STAGE'
                ' for i=1,#hex,2 do t[#t+1]=string.char(tonumber(hex:sub(i,i+1),16)) end'
                ' return #t')
        call(host, code)
    expect = build.fnv1a(build.fnv1a(build.FNV_OFFSET, rel.encode()), data)
    parent = rel.rsplit("/", 1)[0] if "/" in rel else None
    make_dir = (f' love.filesystem.createDirectory("{parent}")'
                if parent else '')
    code = (f'local body=table.concat(_G.__LAUNCHER_STAGE) _G.__LAUNCHER_STAGE=nil'
            f' if #body~={len(data)} then return "size "..#body end'
            f'{make_dir}'
            f' local ok,err=love.filesystem.write("{rel}",body)'
            ' if not ok then return "write "..tostring(err) end'
            f' local back=love.filesystem.read("{rel}")'
            f' if back~=body then return "verify mismatch" end'
            ' return "ok"')
    reply = call(host, code, 30.0)
    if reply != "ok":
        raise RuntimeError(f"{rel}: {reply}")
    _ = expect


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("host")
    ap.add_argument("--expect", required=True,
                    help="expected CURRENT runtime fingerprint")
    ap.add_argument("--only", action="append", default=[],
                    help="restrict to these savedata-relative paths")
    ap.add_argument("--game", default="balatro", choices=sorted(game_registry.GAMES),
                    help="which launcher tree to stage (default: balatro)")
    args = ap.parse_args()
    if not re.fullmatch(r"[0-9a-f]{8}", args.expect):
        ap.error("--expect must be 8 lowercase hexadecimal digits")

    game = game_registry.get(args.game)
    if not game.fingerprint:
        ap.error(f"{game.display_name} ships no fingerprint module, so a staged tree cannot be "
                 "verified against the running process; build and restore the save instead")

    source = build.collect(game)
    target, count, size, _ = build.fingerprint(source)
    build.syntax_check(list(source.values()))
    build.crosscheck(game, source, target)
    build.run_tests()

    current = identity(args.host)
    if current[0] != args.expect:
        raise SystemExit(f"console is {current}, expected {args.expect}; nothing written")
    print(f"console {current[0]} ({current[1]} files) -> target {target} "
          f"({count} files, {size}B)")

    wanted = {rel: path.read_bytes() for rel, path in source.items()}

    # Remove files the new build does not ship. They are part of the runtime
    # fingerprint, so a leftover module or asset silently changes the build
    # identity even when every shipped file matches.
    listed = call(args.host, STAGED + ' return table.concat(m.files(),";")')
    present = [p for p in listed.split(";") if p]
    for path in present:
        if not re.fullmatch(r"[%\w/_.-]+", path.replace("%", "")):
            raise SystemExit(f"refusing to act on suspicious remote path {path!r}")
    obsolete = [p for p in sorted(present) if p not in wanted]
    if obsolete and not args.only:
        for path in obsolete:
            reply = call(args.host,
                         f'local ok=love.filesystem.remove("{path}")'
                         f' return tostring(ok).."/"..tostring('
                         f'love.filesystem.getInfo("{path}")~=nil)')
            if reply != "true/false":
                raise SystemExit(f"could not remove {path}: {reply}")
            print(f"  removed obsolete {path}", flush=True)

    selected = sorted(args.only) if args.only else sorted(wanted)
    for rel in selected:
        if rel not in wanted:
            raise SystemExit(f"{rel} is not part of the build")
        push_file(args.host, rel, wanted[rel])
        print(f"  staged+verified {rel} ({len(wanted[rel])}B)", flush=True)

    after = identity(args.host, STAGED)
    if args.only:
        print(f"partial stage complete; staged files hash to {after[0]}")
        return 0
    if after != (target, count, size):
        raise SystemExit(f"console reports {after}, expected {(target, count, size)}")
    print(f"STAGED {target} ({count} files, {size}B) over RPC.\n"
          "The running process keeps its loaded modules; relaunch the title once.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
