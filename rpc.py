#!/usr/bin/env python3
"""Client for the launcher's main-thread Lua RPC server.

One Lua chunk per connection, framed by shutdown(SHUT_WR).

There is no authentication and no transport security: every connection gets
arbitrary Lua execution inside the title.

Usage:
  rpc.py <ip> 'return 2+2'
  rpc.py <ip> --file chunk.lua
"""
from __future__ import annotations

import argparse
import socket
import sys
from pathlib import Path

DEFAULT_PORT = 9026


def send(host: str, port: int, payload: bytes, timeout: float = 15.0) -> bytes:
    with socket.create_connection((host, port), timeout=timeout) as s:
        s.sendall(payload)
        s.shutdown(socket.SHUT_WR)          # this is the request terminator
        chunks = []
        while True:
            try:
                b = s.recv(65536)
            except socket.timeout:
                break
            if not b:
                break
            chunks.append(b)
    return b"".join(chunks)


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("host")
    ap.add_argument("request", nargs="*", help="command or Lua chunk")
    ap.add_argument("-p", "--port", type=int, default=DEFAULT_PORT)
    ap.add_argument("--file", type=Path, help="send this file's contents as the request")
    ap.add_argument("--restart", "--reset", action="store_true",
                    help="UNSAFE LÖVE Lua-state restart: refused locally")
    ap.add_argument("--os-relaunch", action="store_true",
                    help="queue HOS cmd12 title relaunch after the RPC reply; user selection required")
    ap.add_argument("--allow-title-exit", action="store_true",
                    help="required acknowledgment: the title exits and may need manual recovery")
    ap.add_argument("--allow-user-prompt", action="store_true",
                    help="required acknowledgment: HOS asks which user to use before reopening")
    ap.add_argument("-t", "--timeout", type=float, default=15.0)
    args = ap.parse_args()

    def do(payload: bytes) -> bytes:
        out = send(args.host, args.port, payload, args.timeout)
        return out

    if args.restart:
        ap.error("remote restart is disabled: love.event.quit('restart') has "
                 "crashed this title. Relaunch it from HOME, or hot-load an "
                 "isolated module with repl_load.py; no RPC is sent.")

    if (args.allow_title_exit or args.allow_user_prompt) and not args.os_relaunch:
        ap.error("--allow-title-exit/--allow-user-prompt require --os-relaunch")
    if args.os_relaunch:
        if not (args.allow_title_exit and args.allow_user_prompt):
            ap.error("--os-relaunch closes the title and requires an on-console "
                     "user selection; add BOTH --allow-title-exit and "
                     "--allow-user-prompt after arranging recovery. No RPC sent.")
        if args.request or args.file:
            ap.error("--os-relaunch cannot be combined with a Lua request")
        output=do(b'return BL:scheduleRelaunch()').decode("utf-8", "replace")
        sys.stdout.write(output)
        if not output.startswith("-> OS relaunch queued after RPC reply"):
            return 1
        sys.stdout.write("Select a user on the Switch; the acknowledgment "
                         "does not itself prove a new boot.\n")
        return 0

    if args.file:
        payload = args.file.read_bytes()
    elif args.request:
        payload = " ".join(args.request).encode()
    else:
        payload = sys.stdin.buffer.read()

    sys.stdout.write(do(payload).decode("utf-8", "replace"))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
