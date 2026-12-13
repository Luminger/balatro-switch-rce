#!/usr/bin/env python3
"""Stage launcher Lua over the ALREADY RUNNING FTP/RPC servers; no save restore.

Checks the console's runtime fingerprint, downloads existing Lua to memory
for same-session rollback, uploads only changed source files, reads each back,
then deletes obsolete experiment modules via RPC. The current process keeps
its already-loaded code until a normal title relaunch. Never restarts it
implicitly: an untested restart method must not strand the FTP lifeline.

Staging needs the launcher's own `stamp` module to report a runtime
fingerprint, so it only applies to games whose tree ships one (today:
Balatro). The fingerprint-less third-party ports in `games.py` are build-and-restore
only; this script refuses them rather than staging bytes it cannot verify.

Usage: python3 deploy.py 192.168.131.151 --expect fc1c9d2d
"""
from __future__ import annotations

import argparse
import ftplib
import io
import re
import sys
from pathlib import Path

import build
import games as game_registry
import rpc

HERE = Path(__file__).resolve().parent


def remote_eval(host: str, body: str) -> str:
    output = rpc.send(host, 9026, body.encode(), timeout=20).decode("utf-8", "replace")
    if not output.startswith("-> "):
        raise RuntimeError(f"RPC failed: {output[:400]}")
    return output[3:].strip()


def remote_identity(host: str) -> tuple[str, int, int]:
    text = remote_eval(host, 'local id,n,bytes=require("launcher.fingerprint").compute();'
                             'return string.format("%s|%d|%d",id,n,bytes)')
    m = re.fullmatch(r"([0-9a-f]{8})\|(\d+)\|(\d+)", text)
    if not m:
        raise RuntimeError(f"unparseable runtime fingerprint: {text!r}")
    return m.group(1), int(m.group(2)), int(m.group(3))


def remote_files(host: str) -> list[str]:
    text = remote_eval(host, 'return table.concat(require("launcher.fingerprint").files(),";")')
    paths = text.split(";") if text else []
    # Mirrors TRACKED in src/lua/launcher/fingerprint.lua: launcher code plus launcher
    # assets, in the launcher's own directories only.
    allowed = re.compile(r"(?:launcher/|workers/)?[A-Za-z0-9_-]+\.lua"
                         r"|launcher/assets/[A-Za-z0-9_-]+\.ttf")
    if not paths or any(not allowed.fullmatch(p) for p in paths) \
            or len(paths) != len(set(paths)):
        raise RuntimeError(f"invalid remote listing: {paths!r}")
    return sorted(paths)


def fingerprint_bytes(files: dict[str, bytes]) -> str:
    h = build.FNV_OFFSET
    for path in sorted(files):
        h = build.fnv1a(build.fnv1a(build.fnv1a(h, path.encode()), b"\0"), files[path])
    return f"{h:08x}"


def download(ftp: ftplib.FTP, path: str) -> bytes:
    chunks: list[bytes] = []
    ftp.retrbinary(f"RETR {path}", chunks.append)
    return b"".join(chunks)


def upload(ftp: ftplib.FTP, path: str, data: bytes) -> None:
    ftp.storbinary(f"STOR {path}", io.BytesIO(data))
    got = download(ftp, path)
    if got != data:
        raise RuntimeError(f"FTP roundtrip differs at {path}")


def remove_files(host: str, paths: list[str]) -> None:
    if not paths:
        return
    quoted = ",".join('"' + p + '"' for p in paths)  # names validated above
    result = remote_eval(host,
        'local paths={' + quoted + '};local out={};'
        'for _,p in ipairs(paths) do out[#out+1]=tostring(love.filesystem.remove(p)) end;'
        'local committed=love.filesystem.append("launcher_log.txt","[SYS] removed obsolete Lua\\n");'
        'return table.concat(out,",").."|"..tostring(committed)')
    if result != ",".join("true" for _ in paths) + "|true":
        raise RuntimeError(f"remote file cleanup failed: {result!r} for {paths!r}")


def connect_ftp(host: str) -> ftplib.FTP:
    # ftplib's default is 21; this launcher deliberately listens on 5000.
    ftp = ftplib.FTP(timeout=20)
    ftp.connect(host, 5000)
    ftp.login(user="nx", passwd="")
    ftp.set_pasv(True)
    return ftp


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("host", help="current console IP; title must already be listening")
    ap.add_argument("--expect", required=True, help="expected CURRENT runtime fingerprint")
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
    target_id, count, size, _ = build.fingerprint(source)
    build.syntax_check(list(source.values()))
    build.crosscheck(game, source, target_id)
    build.run_tests()
    current = remote_identity(args.host)
    if current[0] != args.expect:
        raise RuntimeError(f"console is {current}, expected fingerprint {args.expect}; no files changed")
    listed = remote_files(args.host)
    if len(listed) != current[1]:
        raise RuntimeError("remote file count disagrees with runtime fingerprint")

    ftp = connect_ftp(args.host)
    try:
        originals = {path: download(ftp, path) for path in listed}
        if fingerprint_bytes(originals) != args.expect:
            raise RuntimeError("FTP bytes disagree with runtime fingerprint; refusing to stage")
        wanted = {path: src.read_bytes() for path, src in source.items()}
        changed = [path for path in sorted(wanted) if originals.get(path) != wanted[path]]
        obsolete = sorted(set(originals) - set(wanted))
        print(f"console {args.expect}: {len(changed)} changed/new, {len(obsolete)} obsolete Lua")
        updated: list[str] = []
        deleted: list[str] = []
        try:
            for path in changed:
                upload(ftp, path, wanted[path])
                updated.append(path)
                print(f"  uploaded+verified {path}", flush=True)
            for path in obsolete:
                remove_files(args.host, [path])
                deleted.append(path)
                print(f"  deleted obsolete {path}", flush=True)
            verified = remote_identity(args.host)
            if verified != (target_id, count, size):
                raise RuntimeError(f"console after stage: {verified}, expected {(target_id,count,size)}")
        except Exception:
            print("stage failed; restoring previous Lua bytes over FTP", file=sys.stderr)
            for path in reversed(updated):
                if path in originals:
                    upload(ftp, path, originals[path])
                else:
                    remove_files(args.host, [path])
            for path in deleted:
                upload(ftp, path, originals[path])
            raise
        print(f"STAGED {target_id} ({count} Lua files, {size}B).")
        print("The running process still uses its loaded modules. Relaunch the title once;")
        print("then verify RPC/FTP and remove old launcher_boots.txt/launcher_net_enabled via RPC.")
        return 0
    finally:
        ftp.close()


if __name__ == "__main__":
    raise SystemExit(main())
