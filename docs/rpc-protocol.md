# The launcher RPC protocol (JSONRPC/1)

The launcher exposes an unauthenticated JSON-RPC 2.0 server on TCP 9026
(FTP on 5000, PASV 5001). Two clients in this repository speak it: `loverce`, the
command-line client (`src/rust/`, with the protocol in the `loverce-proto`
crate), and `clients/python/loverce_rpc.py`, a library for scripts. Both are
tested against the same vectors, `test/protocol_vectors.json`.

The server runs only in a dedicated worker thread, so it keeps answering
while the main thread is busy, blocked in a native call, or wedged. There
is no main-thread server and no fallback: a worker that cannot start is a
reported network error the launcher retries. `ping` reports `host`
(`"worker"`) and `forwards`, whether it can reach the main thread for a
`target="main"` eval.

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
| `ping` | - | `{protocol, host, forwards, seq, handled, clients, uptime}` |
| `eval` | `{chunk, quota?, target?, timeout?}` | the chunk's return value, marshalled |
| `load` | `{name, source}` | `{loaded, digest}` |
| `journal` | `{after_seq}` | array of journal entries after `seq` |
| `attest` | - | launcher-side identity snapshot |

`eval` runs the chunk in a coroutine under an instruction-count quota
(default 2e9; `quota: 0` disables it and the interpreter forcing). Output
captured from `print` survives **only in the error `data.output`**; on a
successful eval the response carries just the chunk's marshalled return
value and the print output is discarded.

`target` selects WHICH Lua state runs the chunk. States do not share
memory, so this decides what the chunk can even see.

| target | runs in | sees |
|---|---|---|
| `host` (default) | the state serving this connection | that VM's own globals |
| `worker` | the serving worker | the worker's globals; survives a wedged main thread |
| `main` | the launcher's state | `BL`, console status and local readiness |

Work belongs where it runs, so the default is the serving state and
nothing crosses a thread boundary by accident. `main` is for reaching the
launcher's STATE and is never a timing path: that thread pumps events,
runs update, may paint a whole console frame and blocks outright for any
native call it makes, so its latency is whatever it happens to be doing.
A request that cannot be satisfied in the requested state is an error
(105), never silently run somewhere else - a chunk evaluated in the wrong
state would read the wrong globals and answer plausibly but wrongly.

`timeout` bounds a `main` request. Exceeding it returns 106, which is
also the oracle for "the main thread is not answering": the serving
worker keeps answering everyone else throughout.

`load` compiles `source` and registers it under `package.loaded[name]`
with reload semantics (an existing module is unloaded first). `digest` is
the FNV-1a of the source (Lua double arithmetic, first 4 KiB) and matches
`loverce_rpc.fnv32a`.

`journal` returns the server's ring of the last 64 requests:
`{seq, method, digest, t0, t1, state, code, head}`. A request that lost
its transport can be resolved after reconnecting by digest: state `done`
plus a parseable `head` means the outcome is known (short replies are
fully contained in the head); `running` means still executing; absent
means it never arrived. `loverce_rpc.LauncherClient.settle(pending)` implements
this; there is deliberately no re-send API.

`journal` entries carry `t0` and `t1` from the CONSOLE's clock, so
`t1 - t0` is what a request actually cost there. A duration measured by
the client includes the network and the console's scheduler, which over
Wi-Fi to a handheld is most of it - measured here, `return 41+1` cost
0.17 ms on the console inside a 141 ms round trip. Anything
timing-sensitive has to use the server's number, or it tunes for the
network. `loverce_rpc.LauncherClient.timed()` returns both.

`attest` is registered by the worker that serves and reports
`{state, host, build, port, sdk, forwards}`.

## The earlier protocol (releases v1.0.0 and v1.1.0)

Those two releases speak a different protocol on the same port. A connection
carries **one** Lua chunk: the client sends it and closes its sending side,
the launcher evaluates it in its main state, and answers in text, then
closes.

```
client ->   <Lua source>, then shutdown(write)      at most 32768 bytes
server ->   <anything the chunk printed, one line each>
            "-> " .. tostring(result)               or  "error: " .. message
```

A chunk that does not compile is answered `compile error: ...`. There are
no methods, no targets and no journal: only the main state, and only what
`tostring` makes of one return value.

`loverce` speaks it for one purpose: updating such a launcher. `slots` and
`install` first find out which protocol is in front of them, by sending a
probe chunk on a connection of its own: a JSON-RPC launcher answers anything
that is not its opener with the line `JSONRPC/1 expected`, and an earlier
one evaluates the probe. Every other command assumes JSONRPC/1 and does not
probe; against an earlier launcher it gets no reply, and says that the
launcher has to be updated first. The Python client speaks only JSONRPC/1.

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
| 105 | eval target unreachable from this server | - |
| 106 | the main thread did not answer in time | `{target, eval_id}` |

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
from loverce_rpc import LauncherClient, RpcError, RpcTransportError
with LauncherClient("192.168.131.152") as c:
    c.eval("return 41+1")                 # -> 42
    c.load("exp.mod", open("mod.lua").read())
    c.settle(lost_request)                # journal lookup, never a resend
```

Command line: `loverce run <ip> 'return 2+2'`, `loverce run <ip> --file
chunk.lua`, `loverce run <ip> --time 'return 1'` (also prints the
console-side duration), `loverce status <ip> --journal`.
