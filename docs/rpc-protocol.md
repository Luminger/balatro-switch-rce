# The launcher RPC protocol (JSONRPC/1)

The launcher exposes an unauthenticated JSON-RPC 2.0 server on TCP 9026
(FTP on 5000, PASV 5001). It is spoken by `bl_rpc.py` (library) and
`rpc.py` (CLI) in this repository, and by the worker-thread experiment
payload on :9027.

## Wire

```
TCP connect
  client ->   "JSONRPC/1\n"                     10-byte opener, once
  client ->   [4-byte LE length][UTF-8 JSON]    one JSON-RPC 2.0 request
  server ->   [4-byte LE length][UTF-8 JSON]    one JSON-RPC 2.0 response
  ... any number of requests per connection ...
```

- The connection persists until either side closes it or the server's
  per-connection idle timeout (default 20 s) expires with no bytes moving.
- Multiple clients are served concurrently (default cap 4).
- A connection that opens with anything other than the opener is answered
  with one readable line, `JSONRPC/1 expected`, and closed. The opener's
  first four bytes read as a frame length far exceed the request cap, so it
  can never be mistaken for a frame.
- Frame caps: 512 KiB per request, 1 MiB per response.
- Batches (request arrays) are not supported; notifications (requests
  without `id`) are executed but never answered.

## Methods

| method | params | result |
|---|---|---|
| `ping` | - | `{protocol, seq, handled, clients, uptime}` |
| `eval` | `{chunk, quota?}` | the chunk's return value, marshalled |
| `load` | `{name, source}` | `{loaded, digest}` |
| `journal` | `{after_seq}` | array of journal entries after `seq` |
| `attest` | - | launcher-side identity snapshot |

`eval` runs the chunk in a coroutine under an instruction-count quota
(default 2e9; `quota: 0` disables it and the interpreter forcing). Output
captured from `print` is returned in `result.output` (also on errors).

`load` compiles `source` and registers it under `package.loaded[name]`
with reload semantics (an existing module is unloaded first). `digest` is
the FNV-1a of the source (Lua double arithmetic, first 4 KiB) and matches
`bl_rpc.fnv32a`.

`journal` returns the server's ring of the last 64 requests:
`{seq, method, digest, t0, t1, state, code, head}`. A request that lost
its transport can be resolved after reconnecting by digest: state `done`
plus a parseable `head` means the outcome is known (short replies are
fully contained in the head); `running` means still executing; absent
means it never arrived. `bl_rpc.BlRpcClient.settle(pending)` implements
this; there is deliberately no re-send API.

`attest` is registered by the app (dispatch extension) and reports
`{state, build, handled, sdk}`.

## Error codes

JSON-RPC spec codes for protocol faults (`-32700` parse, `-32600`
invalid request, `-32601` unknown method, `-32602` bad params, `-32603`
internal). Application codes:

| code | meaning | data |
|---|---|---|
| 100 | compile error | the loadstring message |
| 101 | runtime error | `{traceback, output}` |
| 102 | quota exceeded | `{traceback, output}` |
| 103 | request too large | - |
| 104 | unserializable result | `{tostring, output}` |

## Resilience boundary

The protocol is resilient against accidents, not hostile code:
compile and runtime errors, infinite loops (quota), stack overflow, OOM
and malformed input all return error responses. Deliberate calls into
the port's broken cdata call stub (`lj_vm_ffi_call` is a UDF) or cdata
metamethods remain instantly fatal, and a native call that blocks cannot
be interrupted by the quota hook. There is no authentication; every
connection is arbitrary Lua execution inside the title by design.

## Client

```python
from bl_rpc import BlRpcClient, RpcError, RpcTransportError
with BlRpcClient("192.168.131.152") as c:
    c.eval("return 41+1")                 # -> 42
    c.load("exp.mod", open("mod.lua").read())
    c.settle(lost_request)                # journal lookup, never a resend
```

CLI: `rpc.py <ip> 'return 2+2'`, `rpc.py <ip> --file chunk.lua`,
`rpc.py <ip> --file svc.lua --as fs.svc`, `rpc.py <ip> --method ping`.
