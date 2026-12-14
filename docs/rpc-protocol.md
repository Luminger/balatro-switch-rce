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
  server ->   [4-byte LE length][UTF-8 JSON]    a notification, unasked for
```

- The server speaks first for one thing: a connection that asked to follow
  the log is sent `log` **notifications** - frames with a `method` and no
  `id` - as lines are written. No reply is expected and none may be sent. A
  client therefore reads frames, not replies: a frame without an `id` is put
  aside, whatever it was waiting for. Both clients do this.
- **An empty frame is a heartbeat**: four zero bytes, a length with nothing
  after it. It is not a request, is not journalled and is never answered;
  it says the sender is still there. A follower answers every `log` frame
  with one (see *Following the log*).
- The connection persists until either side closes it or the server's
  per-connection idle timeout (default 20 s) expires with no bytes moving.
  A connection that is following is **exempt** from that timeout while it
  is keeping up: its bytes move when the log says something, which may be
  minutes apart. What it is held to instead is its heartbeats. Once bytes
  are waiting for a follower that does not take them, the timeout applies
  to it like to anyone else.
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
| `log.tail` | `{from?}` | `{first, last, held, lines}` |
| `log.subscribe` | `{from?}` | the same, and this connection then follows |
| `log.unsubscribe` | - | `{following, was_following, last}` |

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

### Following the log

The log is **pushed, not polled**. Whichever Lua state logs a line - main,
a worker, a thread a payload started - hands it itself to the state that
serves RPC (`launcher.log_stream`, a love.thread channel), and that one
writes it to every connection that subscribed, in the same pass of its
loop. Nothing asks whether there is anything new.

The path does **not go through the main thread**. The screen's copy of a
worker's line waits for main to draw it; the follower's copy does not. So
what a worker or a payload's own thread logs reaches a follower while main
is busy, and after main has wedged, which is when a log is worth most. A
payload that does its work in a thread therefore needs no status channel of
its own and no call to poll it with: it logs. (Measured on the emulator on
all four titles: with main asleep for six seconds, a line logged in the
worker reaches the follower before main wakes.)

`log.subscribe` answers with the lines the server is holding and marks the
connection; from then on new lines arrive as `log` notifications:

```json
{"jsonrpc": "2.0", "method": "log",
 "params": {"first": 41, "last": 43, "held": 200, "lines": ["...", "...", "..."]}}
```

Every batch carries the **numbers** of its lines: `first` is the number of
its first line, or where the next line will be when it is empty, and `last`
is the newest line the launcher has. A reader compares `first` with the
`last` it already had, so "nothing new" and "I missed some" never look
alike - and `held` says how many lines the server keeps for a reader that
joins (default 200). Lines are numbered where they are published, under one
lock, so the numbers are one order over every state; the count is the
title's, not the server's, and a replacement RPC worker goes on from it.

A follower is never allowed to grow the server. One frame at a time is in
flight to it: while that frame has not been taken, nothing more is queued,
the lines written meanwhile go out together in the next frame, and any that
fall out of the server's hold first show up as a gap in the numbers rather
than as a silently shorter log.

**A follower that has gone is found.** There are two ways to go:

- It closes its connection. The server sees that on its next pass, by the
  read that returns end-of-file, and the client slot is free at once.
- It vanishes: powered off, out of range, roamed to another address. That
  closes nothing, and its socket on the console goes on accepting what is
  written to it until the network stack gives up retransmitting, minutes
  later. So a follower is asked to prove it is there. The server writes to
  it at least once every `keepalive` seconds - an empty `log` frame when
  there is nothing to say - and the follower **answers every `log` frame
  with a heartbeat**. A follower from which nothing has been received for
  `2 * keepalive + 5` seconds is sent a last frame carrying
  `"end": "nothing heard from this follower for N s"` and closed.

`keepalive` is 25 s unless the subscription asks for another (`{"keepalive":
seconds}`, 1 to 60); the reply names the one that applies. A shorter one
finds a lost follower sooner and tells the client sooner that the console is
gone: nothing arriving for about twice the keepalive means it is.

The heartbeat is sent when a frame is **read**, so a follower has to keep
reading. That is deliberate - a client that no longer reads is, to the
console, the same as one that is gone - and it is why both clients read on
a thread of their own where the consumer may stall: `loverce logs` goes on
answering while its output is blocked by a pager, and `LogFollower` in the
Python client collects in the background for code that looks at the log
only now and then.

**At most two connections follow at once**, out of the four the server
accepts, so the other two are always free for calls. A third subscription
is accepted and displaces the oldest follower, which is sent one last `log`
frame carrying `"end": "displaced by a newer follower"` and is then closed.
The newest wins on purpose: a client coming back after a Wi-Fi roam should
not have to wait out its own ghost.

Line numbers start again with each title session. A `from` larger than the
newest line is therefore read as "nothing read yet" and answered with
everything held. A line is stamped when it is served, with the wall time as
the launcher knows it then; before it knows, with uptime (`+HH:MM:SS.mmm`).

`log.tail` is the same answer without subscribing, for one look. `from`
selects the lines after that number; omitted, everything held.

The clients: `loverce logs` (and `--once`), `Client::subscribe_logs` /
`next_log` in Rust, `LauncherClient.follow_logs()` in Python.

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

`loverce` speaks it for one purpose: finding such a launcher and updating
it. `status`, `slots` and `install` first find out which protocol is in
front of them, by sending a probe chunk on a connection of its own: a
JSON-RPC launcher answers anything that is not its opener with the line
`JSONRPC/1 expected`, and an earlier one evaluates the probe. `status` then
reports the state, build and image of an earlier launcher and says to update
it. Every other command (`run`, `stage`, `logs`) assumes JSONRPC/1 and does
not probe; against an earlier launcher it gets no reply, and says that the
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
    for number, line in c.follow_logs():  # pushed as they are written
        ...                               # line is None where lines were missed
```

`follow_logs()` yields until the connection is lost, and has to be consumed
as it yields. A script that also wants to make calls uses `subscribe_logs()`
and `next_log(wait)` instead and calls in between: the connection carries
both, and a line that arrives while a reply is awaited is kept for the next
`next_log`. Code that looks at the log only now and then - a harness
between steps, a tool an LLM calls - uses `LogFollower`, which follows on a
connection and a thread of its own and keeps the lines:

```python
from loverce_rpc import LogFollower
with LogFollower("192.168.131.152") as log:
    ...                                   # anything, for as long as it takes
    log.lines(after=seen)                 # [(number, line), ...] collected meanwhile
    log.wait_for("campaign finished", timeout=600)
```

Command line: `loverce run <ip> 'return 2+2'`, `loverce run <ip> --file
chunk.lua`, `loverce run <ip> --time 'return 1'` (also prints the
console-side duration), `loverce status <ip> --journal`, `loverce logs <ip>`
(follows; `--once` for one look, `--numbers` to show line numbers).
