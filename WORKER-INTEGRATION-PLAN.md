# Worker-thread services integration plan (balatro-switch-rce)

**Status:** NOT STARTED. Design agreed with operator 2026-11-08.
**REVISED 2026-11-08** after re-reading the current code: four corrections
below (REV-1..REV-4) change the design. Read those before the body; where
they conflict with the original items, the revision wins.
**Goal:** Move RPC and FTP into two separate `love.thread` workers on the
STANDARD ports, replacing the main-thread services. The main thread keeps
only orchestration, drawing, frame gating, hooks, and the stage committer.

## REVISIONS (supersede the items below where they conflict)

### REV-1: eval runs where the connection is served; main is a STORE
(supersedes the earlier "default to main" revision - operator correction)

Operator: "the fs race tooling must not be held in main... the only reason
we have main around is as a shared storage of things, but it can't be for
any time critical shit between the threads - we need something faster".

This settles two things at once.

**Work belongs where it runs.** The race tooling lives in a worker, so
`eval` defaults to the state serving the connection (`target="host"`). A
worker-hosted server runs it in the worker; the in-process fallback runs it
in main. Nothing silently reaches across a thread boundary.

**Main is a shared store and the orchestrator, never a fast path.** It
holds BL, the console, the relaunch gate and the save-commit stage records.
Its loop pumps events, runs update, may paint a whole console frame, and
blocks outright for the duration of any native call it makes: latency
through it is variable and unbounded. `target="main"` exists for STATE,
never for TIMING.

`bl/evalbridge.lua` is therefore explicitly the SLOW path. Its deferred
reply design is not an optimisation - it exists because main is unreliable
enough that a parked request must never stall the server that is still
answering everyone else. A timeout is the "main is wedged" observation, not
a bug.

**Open: the fast path.** Anything time critical must stay inside ONE
worker, or use a primitive built for it. Channels are the wrong tool: they
copy, they take a lock, and the wakeup is at the mercy of the scheduler.
The right primitives already exist and are proven in balatro-fs-race -
shared FFI memory with the address handed over once, and Horizon events for
signalling (event_init/signal/poll/join, barrier_control). The launcher
should expose a clean shared-buffer primitive rather than have each worker
reinvent one.

Hazard to settle when that is built: `ffi.new` memory is owned by the
allocating VM's collector. A buffer shared by address must be anchored for
the consumer's whole lifetime, or allocated from something the collector
does not own.

### REV-5: the fast path exists and is measured (closes REV-1's open item)

REV-1 left "the fast path" open. It is built and hardware-measured.

**Native calls got 4x cheaper first.** A call cost 183 us - not the
instruction, reaching it. This VM has the DynASM FFI blocks missing, so
there is no direct call path, and in that same VM an ffi.cast costs ~1.4 us
against ~0.2 us for a store through an existing pointer. construct() spent
143 us on ~120 casts; call_ptr spent 40 us building a coroutine and two
tostring()+pattern lookups per call. All of it was invariant and is now
cached. 183 us -> 43 us, which benefits every native call the launcher
makes, sockets included.

**bl/shm.lua + bl/xthread.lua + bl/sync.lua.** love.thread threads share an
address space, so there is no shared-memory object and NOTHING TO LEAK -
which is why the address arbiter (svcWaitForAddress/svcSignalToAddress) was
chosen over event handles, whose leak means TargetLocked until a real
process restart.

Because any ordering operation is a native call, the design amortises them:
messages stage and publish together, space is handed back in batches, the
read path needs no barrier at all (ARM orders a load against the load that
produced its address), and a wake happens only when a consumer has
announced in shared memory that it is asleep.

Measured on console: empty poll 0.45 us and zero native calls; batched
round trip 6.1 us/msg; unbatched 84 us; 60 KB messages at 324 MB/s; the
arbiter's 50 ms timeout accurate to 0.3 ms.

**bl/evalbridge.lua now rides the rings** and routes replies by id (the
channel version would hand one client's result to another when more than
one eval was parked). Hardware: three evals served in one tick and polled
out of order, each getting its own answer; 225 us per round trip including
loadstring and the eval; a 5 s timeout landing exactly.

Still true: this is main's STATE, never a timing path. Time-critical work
stays inside one worker and uses these rings directly.


### REV-2: spawn in a thread first, fall back to main only on failure
Operator: "there's no reason for the threads not to work". Agreed - the
fallback is not a hedge against the design, it is a cheap guard against the
ONE unrecoverable state (console with zero services, recoverable only by
re-pushing the save over hardware).

Design: for each service, `start_network` tries the worker first; if the
spawn, the bind, or the config handshake fails, it constructs that service
in-process exactly as today and logs the degradation loudly. Both paths use
the SAME `bl/rpc.lua` / `bl/ftp_server.lua` module, so the fallback is
wiring, not a second implementation to maintain.

### REV-2b: migrate ONE service at a time (operator)
Do not convert both services in one step. Order:
  1. RPC -> worker on :9026, FTP stays in-process on :5000/:5001.
     Hardware-soak it. The untouched FTP is the recovery channel while the
     RPC wiring is new.
  2. FTP -> worker on :5000/:5001, with the now-proven RPC worker as the
     recovery channel.
This also stages the REV-4 filesystem-writer question: step 1 does not add
a second writer at all, so it is isolated to step 2.

### REV-3: do NOT vendor the fs-race service chain (corrects item 2 / Q1)
The original plan leaned toward copying ~40 KB of fs-race service-chain code
(ipc_packet, path_packet, domain_packet, service_*, svc, savefs) into the
launcher save so the FTP worker can mount account saves at boot.

That breaks the deliberate repo split ("launcher stays dumb transport +
instrumentation; the FSM/exploit stays in balatro-fs-race") and the
no-auto-loading rule from the v4 manifest lesson.

Design: the FTP worker boots with NO mounts. The mount ROUTER already lives
in the launcher (commit 98fbe1a); only the BACKEND is injected at runtime
from balatro-fs-race over RPC when mounts are actually wanted. Mounts are
an exploit-time tool, not a launcher feature.

### REV-4: concurrent love.filesystem writers CRASH this port (RESOLVED)

Measured, not assumed. Four runs of write + read-back cycles with
self-describing payloads:

  A  worker writes alone, main silent        400/400 clean
  B  main writes alone, no worker            400/400 clean
  C  both concurrently, unsynchronised       PROCESS DIED
  D  both concurrently, every op under lock  400 + 400 clean

Run C died with main on its 1st iteration and the worker on its 13th.
One variable separates it from A and B: concurrency. The failure is a
crash inside PhysFS rather than corruption - the files C left behind were
intact, and D produced 0 torn lines across 801 appends.

Consequence: FTP-in-a-worker (step 2) is GATED on bl/lock.lua, which must
wrap every filesystem operation on both sides. Run D is that gate passing,
under genuine contention (395 and 396 contended acquisitions out of 400).

bl/lock.lua is Peterson's algorithm rather than a mutex because this Lua
has no atomic compare-and-swap - ffi gives aligned loads and stores and
nothing else, Horizon's own mutex does its CAS in userspace so
svcArbitrateLock cannot be borrowed, and svcCreateEvent would hand back a
handle whose leak means TargetLocked. Peterson's needs only aligned loads,
aligned stores and a barrier, and is exactly a two-party protocol - which
is exactly main plus one worker. Two barriers per critical section, about
90 us, so it guards file operations rather than bytes.

Evidence: runs/fs-writer-concurrency-20261108T211935Z/analysis.md


## Context (what exists and works, all hardware-verified)

- Worker RPC on :9027 (experiment `payloads/rpc_thread.lua`, generated by
  `tools/make_rpc_thread.py`) — JSON-RPC 2.0, JSONRPC/1 opener, full eval
- Worker FTP on :5010/:5011 with account-save mounts (experiment
  `payloads/ftp_thread.lua`, generated by `tools/make_ftp_thread.py`)
- Worker-side `love.filesystem` reads/writes/removes all work (the old
  thread-174357 "worker writes abort" evidence was confounded)
- The victim trick: `love.graphics={present=love.filesystem.getInfo}` lets
  the unmodified fs service chain run in a worker (a hijack victim only
  needs to BE a C function)
- Frame gating: custom `love.run` in main.lua only draws/presents when
  `console.needs_frame()` says content changed
- Stage committer: `log.stage()` + `bl/savecommit.lua` (mount-table walk +
  byte-gated `FileSystemAccessor::Commit`)
- All modules are in the launcher save (`bl/*.lua`) and workers can read
  them via `love.filesystem.read` — no channel-passing needed for `bl.*`
  modules

## Architecture target

```
Main thread:  game loop, frame gating, hooks, stage committer, orchestration
              NO listeners, NO rpc.new, NO ftp_server.new
RPC worker:   :9026  JSON-RPC 2.0 (JSONRPC/1 opener)
FTP worker:   :5000 control, :5001 PASV, with account-save mounts
```

## Build items (in suggested order)

### 1. RPC worker program (absorb from rpc_thread.lua)
- Bind :9026 (not :9027)
- Module sources: `love.filesystem.read("bl/...")` in the worker (proven)
- Modules: bl/jffi, bl/ffi_call, bl/socket_types, bl/socket, bl/json, bl/rpc
- Worker BL shim: `{state="serving", ffi=ffi, info={sdk_base, off}, log={build_id=...}}`
- `love.graphics={present=love.filesystem.getInfo}` for the victim trick
- eval runs in the worker's own `_G` (the point: survives main-thread lockup)
- Bridge sanity: byte-gated tick gadget (offset 1274432, hex 20e03bd5c0035fd6)
- Relaunch: a JSON-RPC method `relaunch` that pushes "relaunch" on the
  main-thread channel (NOT an eval of BL:scheduleRelaunch from the worker)
- The journal lives in the worker (request digests, seq numbers)

### 2. FTP worker program (absorb from ftp_thread.lua)
- Bind :5000 control, :5001 PASV (not :5010/:5011)
- Module sources: `love.filesystem.read` for bl/* modules
- Modules: bl/jffi, bl/ffi_call, bl/socket_types, bl/socket, bl/ftp,
  bl/ftp_server
- Account mounts: fs service chain + savefs.lua — vendor into the save
  (savefs ~200 lines, the chain ~40 KB total) or load on first mount
  request. fs-race modules needed: ipc_packet, path_packet, domain_packet,
  service_prepare, service_open, service_init, svc, lib/savefs
- Mount UID list: config channel from main (or hardcoded default +
  override)
- `love.filesystem` direct access for the root backend (proven)
- Sleep gadget: SDK SleepThread at 1274112, hex b0cf1214 (byte-gated),
  so the worker doesn't busy-spin

### 3. Main-thread boot integration (app.lua start_network rewrite)
- Keep `socket:initialize()` on main (process-global nifm/bsd:u pool)
- After IP resolution, spawn TWO workers via love.thread.newThread
- Pass config via channels: sdk_base, serialized off table, ports, IP,
  mount UID list
- M.rpc and M.ftp on the main thread GO AWAY — replaced by M.rpc_worker
  and M.ftp_worker (thread handles + control channels)
- Status bar reads IP from the socket adapter (still exists for refresh_ip),
  ports from the worker config
- No more rpc_fd/ftp_fd/pasv_fd on the main thread
- Worker thread code can be embedded strings or FileData (proven both work)

### 4. Rebind/awake coordination
- Main thread detects IP change / wake event (still has socket adapter for
  refresh_ip checks)
- Main pushes "rebind" on each worker's control channel
- Each worker closes its listeners, rebinds on the new IP, pushes "rebound"
- Main waits for both workers to confirm before updating the status bar
- If one worker is stuck, the other still serves (independence is the point)

### 5. Relaunch flow redesign
- `relaunch` becomes a JSON-RPC method on the RPC worker
- The worker pushes "relaunch" on the main-thread channel
- Main thread handles the ack/timing as today (the reply-sent gate)
- `scheduleRelaunch` stays on main; the worker doesn't know about it
- Alternative: worker pushes "reply-sent" on a shared channel so main's
  relaunch gate can consume it (the current ack mechanism, but cross-thread)

### 6. Halt/cleanup path
- `halt_network` currently closes main-thread listeners and servers
- New: push "stop" on each worker's control channel; workers close their
  listeners and push "stopped"
- Main thread doesn't wait (the workers are independent)

### 7. Retire experiment payloads
- DELETE: payloads/rpc_thread.lua, payloads/rpc_thread_stage1.lua,
  payloads/ftp_thread.lua, payloads/thread_bisect.lua
- DELETE: tools/make_rpc_thread.py, tools/make_ftp_thread.py
- DELETE tests: test_rpc_thread_payload.py, test_ftp_thread_payload.py
- Their function is absorbed into the launcher proper

### 8. Tests for the integrated boot
- Boot spawns two workers on the right ports (mock socket adapter)
- Workers bind successfully
- Stop/rebind coordination via channels
- Relaunch ack flows from worker to main
- Worker crash → main detects (threaderror counter) and logs, doesn't die
- The stage committer still works from main (it's main-thread only)

## Open questions (decide before building)

1. **Account mounts: vendor or on-demand?** The fs-race chain (ipc_packet,
   path_packet, domain_packet, service_prepare, service_open, service_init,
   svc, savefs) is ~40 KB. Vendoring puts fs-race code in the launcher save.
   On-demand means the first FTP connection triggers a channel handshake to
   get the modules. Operator leans toward vendoring (simpler, always works).

2. **attest and journal visibility:** The RPC worker owns the journal.
   `attest` reports the worker's view (alive, seq count) but not the main
   thread's state. The stage committer's `bl_stage.txt` records serve as the
   main-thread liveness oracle (they only advance if main is running).
   Acceptable? Or add a main-thread health method the worker proxies?

3. **Worker crash recovery:** If a worker thread errors, `love.threaderror`
   fires on main. Should main attempt to respawn the worker? Or just log
   and leave it down (the other service still works)?

4. **FileData vs embedded string for worker code:** Both work. FileData is
   cleaner (the worker source lives as a .lua file in the save, loaded via
   `love.filesystem.newFileData`). But the worker source is generated from
   the launcher's own module files — needs a build step or runtime read.

5. **One worker or two:** DECIDED — two (operator request). RPC and FTP
   are independent services; one wedging shouldn't take down the other.

## Key implementation notes (from the experiment payloads)

- Workers can't `require` bl.* modules — their package.path doesn't include
  the save. Use `love.filesystem.read` + `loadstring` (proven pattern).
- `Thread:start()` forwards NO varargs on this port — fetch channels by name
  via `love.thread.getChannel("...")`
- `Thread:isRunning()` on an errored thread HARD-CRASHED this port once —
  track liveness via the hooks thread-error counter instead
- Workers have no `love.timer` — use `os.clock` for timing, SDK SleepThread
  gadget for sleeps
- Workers have no `love.graphics` — the victim trick sets
  `love.graphics={present=love.filesystem.getInfo}` (any C function works)
- The console status bar needs the IP: main still owns the socket adapter
  for refresh_ip; workers get the IP via config channel
- The `bl/json.lua` module is now deployed in the save (the old stage1
  workaround is obsolete)
- Eval in the worker has full `_G` access via `__index=_G` on the env
  metatable — this is correct for the threat model (main-thread lockup
  means you WANT the worker to answer independently)

## File map (what goes where)

```
src/bl/app.lua              — boot: spawn workers, no listeners, orchestration
src/bl/rpc_worker.lua       — RPC worker program (from rpc_thread.lua)
src/bl/ftp_worker.lua       — FTP worker program (from ftp_thread.lua)
src/bl/savecommit.lua       — unchanged (main-thread stage committer)
src/bl/console.lua          — unchanged (frame gating)
src/main.lua                — unchanged (custom love.run, frame gating)
```

## Console state (for hardware testing)

- IP: 192.168.131.152
- Current build: image with frame gating + date/timezone clock
- RPC: JSONRPC/1 on :9026 (main thread — will be replaced)
- FTP: mount-router on :5000 (main thread — will be replaced)
- Worker experiments: NOT running (stopped after testing)
- Launcher modules deployed via FTP to the save
- The fs-race repo has the account-save machinery (savefs, service chain)
