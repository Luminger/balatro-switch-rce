#!/usr/bin/env python3
"""JSON-RPC CLI for the launcher's RPC server (the JSONRPC/1 protocol).

A thin wrapper over bl_rpc.BlRpcClient: the positional request is a Lua
chunk (or --file a chunk file) evaluated by the server's eval method.
Everything else - framing, marshalling, the error taxonomy, and the
never-resend rule - lives in bl_rpc.py.

There is no authentication and no transport security: every connection
gets arbitrary Lua execution inside the title.

Usage:
  rpc.py <ip> 'return 2+2'
  rpc.py <ip> --file chunk.lua
  rpc.py <ip> --file chunk.lua --as my.module     (load, not eval)
  rpc.py <ip> --method ping | journal | attest
"""
from __future__ import annotations

import argparse
import json
import pathlib
import sys

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from bl_rpc import (BlRpcClient, RpcError, RpcTransportError)

DEFAULT_PORT = 9026


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("host")
    ap.add_argument("request", nargs="*", help="Lua chunk (or method params)")
    ap.add_argument("-p", "--port", type=int, default=DEFAULT_PORT)
    ap.add_argument("--file", type=pathlib.Path,
                    help="send this file's contents as the chunk")
    ap.add_argument("--as", dest="modname",
                    help="with --file: load as this module instead of evaluating")
    ap.add_argument("--method", choices=["ping", "journal", "attest"],
                    help="call a built-in method instead of eval")
    ap.add_argument("--os-relaunch", action="store_true",
                    help="queue HOS cmd12 title relaunch after the RPC reply; user selection required")
    ap.add_argument("--allow-title-exit", action="store_true",
                    help="required acknowledgment: the title exits and may need manual recovery")
    ap.add_argument("--allow-user-prompt", action="store_true",
                    help="required acknowledgment: HOS asks which user to use before reopening")
    ap.add_argument("-t", "--timeout", type=float, default=15.0)
    args = ap.parse_args()

    if (args.allow_title_exit or args.allow_user_prompt) and not args.os_relaunch:
        ap.error("--allow-title-exit/--allow-user-prompt require --os-relaunch")
    if args.os_relaunch:
        if not (args.allow_title_exit and args.allow_user_prompt):
            ap.error("--os-relaunch closes the title and requires an on-console "
                     "user selection; add BOTH --allow-title-exit and "
                     "--allow-user-prompt after arranging recovery. No RPC is sent.")
        if args.request or args.file or args.method:
            ap.error("--os-relaunch cannot be combined with a Lua request")

    chunk = None
    if args.file:
        chunk = args.file.read_text()
    elif args.request and not args.method:
        chunk = " ".join(args.request)

    try:
        with BlRpcClient(args.host, args.port, args.timeout) as client:
            if args.os_relaunch:
                # Relaunching is a MAIN-THREAD action: it ends in
                # love.event.quit() and is gated on a reply having left
                # the socket. When RPC is served from a worker, BL is not
                # in that VM at all, so the target is explicit.
                output = client.eval("return BL:scheduleRelaunch()",
                                     target="main")
                print(f"-> {output}")
                if not str(output).startswith("OS relaunch queued after RPC reply"):
                    return 1
                print("Select a user on the Switch; the acknowledgment "
                      "does not itself prove a new boot.")
                return 0
            if args.method == "ping":
                print(json.dumps(client.ping(), indent=2))
            elif args.method == "journal":
                for entry in client.journal():
                    print(json.dumps(entry, ensure_ascii=False))
            elif args.method == "attest":
                print(json.dumps(client.attest(), indent=2))
            elif args.modname:
                if chunk is None:
                    ap.error("--as requires --file")
                print(json.dumps(client.load(args.modname, chunk), indent=2))
            else:
                if chunk is None:
                    ap.error("provide a Lua chunk, --file, or --method")
                result = client.eval(chunk)
                if isinstance(result, str):
                    sys.stdout.write(result.rstrip("\n") + "\n")
                else:
                    print(json.dumps(result, ensure_ascii=False))
    except RpcError as e:
        print(f"{e}", file=sys.stderr)
        if e.data is not None:
            print(json.dumps(e.data, indent=2, ensure_ascii=False), file=sys.stderr)
        return 1
    except RpcTransportError as e:
        print(f"transport error (request NOT re-sent): {e}", file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
