#!/usr/bin/env python3
"""Load a Lua module into the running title's main state WITHOUT installing it.

The RPC server caps one request at 32 KiB, so the source is uploaded in
base64 pieces that accumulate in a global, then compiled with loadstring and
placed in package.loaded. Nothing is written to savedata: a title restart
reverts the console to exactly the installed build.

  repl_load.py <ip> src/bl/ffi_call.lua --as bl.ffi_call
"""
from __future__ import annotations

import argparse
import base64
import pathlib
import sys

from rpc import send

PIECE = 16000

# Pure-Lua base64 decode, no ffi and no string.unpack dependency.
DECODER = r'''
local function b64decode(s)
    local A = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
    local map = {}
    for i = 1, 64 do map[A:sub(i, i)] = i - 1 end
    local bits, nbits, out = 0, 0, {}
    for i = 1, #s do
        local c = s:sub(i, i)
        local v = map[c]
        if v then
            bits = bits * 64 + v
            nbits = nbits + 6
            if nbits >= 8 then
                nbits = nbits - 8
                local byte = math.floor(bits / 2 ^ nbits)
                bits = bits - byte * 2 ^ nbits
                out[#out + 1] = string.char(byte)
            end
        end
    end
    return table.concat(out)
end
'''


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("host")
    ap.add_argument("source", type=pathlib.Path)
    ap.add_argument("--as", dest="modname", required=True)
    ap.add_argument("-p", "--port", type=int, default=9026)
    ap.add_argument("--piece", type=int, default=PIECE)
    args = ap.parse_args()

    b64 = base64.b64encode(args.source.read_bytes()).decode()
    pieces = [b64[i:i + args.piece] for i in range(0, len(b64), args.piece)]
    slot = "__repl_" + args.modname.replace(".", "_")

    for n, piece in enumerate(pieces):
        chunk = (f'_G.{slot} = _G.{slot} or {{}}\n'
                 f'local t = _G.{slot}\n'
                 + ("t.parts = {}\n" if n == 0 else "")
                 + f't.parts[#t.parts + 1] = "{piece}"\n'
                 f'return ("piece {n + 1}/{len(pieces)} ok, %d parts"):format(#t.parts)\n')
        out = send(args.host, args.port, chunk.encode(), 30).decode("utf-8", "replace")
        print(out.strip())
        if "ok" not in out:
            return 1

    finish = (DECODER
              + f'local t = _G.{slot}\n'
              f'local src = b64decode(table.concat(t.parts))\n'
              f't.parts = nil\n'
              f'local f, err = loadstring(src, "@{args.source.name}(repl)")\n'
              f'if not f then return "compile error: " .. tostring(err) end\n'
              f'local ok, mod = pcall(f)\n'
              f'if not ok then return "load error: " .. tostring(mod) end\n'
              f'package.loaded["{args.modname}"] = mod\n'
              f'local n = 0; for _ in pairs(mod) do n = n + 1 end\n'
              f'return ("{args.modname}: %d source bytes, %d exports"):format(#src, n)\n')
    print(send(args.host, args.port, finish.encode(), 60).decode("utf-8", "replace").strip())
    return 0


if __name__ == "__main__":
    sys.exit(main())
