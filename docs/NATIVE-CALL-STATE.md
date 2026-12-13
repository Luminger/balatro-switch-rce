# Balatro native calls — state and mechanism (1.0.1f exact SDK)

## Proven on console

- GCfunc `+0x28` VM dispatch; the thunk at SDK `+0x8b1ac`, launderer
  `+0x76410`, and one-pointer calls returned zero Lua results. Evidence:
  `work/balatro-payload/pulled/bl_runD.zip`, boot #11, fingerprint `77ad094a`:
  `jffi_call1_zero=chain ok` and `jffi_call1_ip=nresults=0 ip=0.0.0.0`.
- The native return is **discarded** by the launderer. A zero Lua result count
  does not prove the native callee succeeded. The SDK callee can still crash.
- Native `ffi.cast(...)(...)` calls abort on this build. Neither `ffi.cast` nor
  `package.loaded.ffi` is patched. `love.ffi` is an explicit guarded facade.

## New hardware evidence (one successful instance)

`work/balatro-payload/pulled/BL-context-smoke-171321.zip`, the backup made
at 17:13:21, contains boot #1 of fingerprint `a3de10ec`: `context SAVE only:
MATCH`, with the output address written back at ctx+0, SP=FP (16-byte
aligned), and LR=`sdk_base+0x7643c` (the instruction after the launderer's
`blr`). Boot #2 had a new ASLR base, did **not** repeat the smoke, and
remained console-only. All 15 Lua files in that backup byte-match the source
tree and independently hash to `a3de10ec`. The result proves one execution
of the context *saver* through the existing one-pointer dispatcher; it says
nothing about a restore/pivot, arbitrary integer arguments or scalar returns.
JKSV regenerated its own backup metadata from the live save (including its
real account UID); the *restore archive* we generated has a zero UID.

## New offline finding (restore NOT verified on console)

The prior statement “every indirect call derives its target from x0” was
false. `ROPgadget` found a full context saver/restorer in the exact 1.0.1f
SDK, and **ghidrakit** verified the instructions in the identity-guarded
program `nintendo:/balatro-1.0.1f/fb425c806154ad79/balatro-sdk.flat`
(SHA-256 `fb425c806154ad79d244a9b6022e5c10263706a128a1876feaa1c63998e6f2e4`):

- `+0x56eef0` saves x0–x30 and d0–d31 to `[x0]`, including SP at `+0xf8`
  and LR at `+0x100`; returns `x0=0` at `+0x56ef80`.
- `+0x56ee64` loads x2–x29, x30 and vector registers from `[x0]`, then
  x16=`[x0+0xf8]`, x0/x1=`[x0]`, `mov sp,x16; ret` at `+0x56eee8`.
- `ROPgadget` also found `+0x23dec4: ldp x29,x30,[sp],#0x50; br x8`
  and `+0x8db78: mov x0,xzr; mov sp,x29; ldr x19,[sp,#0x10];
  ldp x29,x30,[sp],#0x20; ret`. Treat these as *candidates*, not a chain.

A full context restore is **not** a working native-call backend. It changes
SP and LR. Entering a target via `ret` leaves LR pointing at the same target;
a bridge must supply a distinct return address and restore the **current
invocation's** SP, x29/x30 before BC_FUNCC resumes. Reusing a saved SP from a
different coroutine or invocation is unsound. No context-restore gadget is in
the launcher.

Independent read-only subagent reviews found SDK `+0x144dd8` as a **conditional**
bridge: `blr x8; str x0,[x19,#0x58]; mov x0,x19`, then restore a fake frame.
Combined with SDK `+0x56ee64` it could load x0–x7, call a chosen native
function, capture its x0 at restore-context+0x58, reload context and let the
launderer return zero. But the captured context's SP came from a *previous*
launder invocation. Nothing proves that address equals the **current** frame;
`jank_ffi.call_ptr` currently creates a fresh coroutine per call. Review verdict:
**FAIL, do not deploy**. A separate exhaustive bounded candidate review found
no whole function that alone loads 3+ arbitrary args, captures x0 and returns
zero; `main+0x11a8a0` comes closest but needs uncontrolled incoming x1/x2,
derives the callee from native x0 and returns the native count/error. Full
read-only child evidence: `artifacts/balatro-native-call-research.task-{1,2}.json`
in the pi-subagents session outputs. The residual search space is not proven
empty.

**Reviewed bridge (2026-11-02; later hardware-validated for GP/x0).**
SDK `nn::os::detail::DispatchFiberContext` at `+0x135cd4` takes two pointers
and saves the **current** launder frame (SP and x19..x30/q8..q15) into a slot
before switching to a fake heap-backed fiber stack. A fake fiber frame sets
x19=our control block, x22=native target and x30=SDK `+0x3aba24`, a gadget
that pops x0..x7 from the fake stack. SDK `+0x32d3c` then executes `blr x22`
and stores full x0 at `[x19+0x10]`; a second GP pop supplies the two slot
pointers in reverse order and returns into the fiber switch, restoring the
original stack from **this same native invocation**. Its saved LR returns to
the launderer at `+0x7643c`, which forces BC_FUNCC's result count to zero.
`launcher/native_call.lua` constructs these frames; the per-call byte preflight
was since removed (identity is the single gate), and the consumed instruction
ranges are instead replayed offline. `test/test_ffi_call.py` checks the exact SDK
SHA-256, full gadget bytes, and replays Lua's constructed frame through both
switch saves, including the second switch's destructive overwrite of consumed
fake-stack words. The reviewed ABI is **at most eight GP arguments x0–x7 and
a scalar/pointer return in x0**; floating-point, aggregate/hidden-x8 and
stack arguments are NOT supported. Initial independent review found a partial
byte gate and scope inflation; both were fixed. A follow-up read-only
Ghidra review now reports **PASS** for the narrowed <=8 GP/x0, same-invocation
chain (`artifacts/balatro-fiber-final-review.md` in the pi-subagents session).
Hardware fingerprint `8c168c9a` (`evidence/fiber-183940`) **passed scalar
capture**: native x0=16, BC_FUNCC saw zero results. The follow-up
`6adc8dbf` (`evidence/fiber-184804`) recorded exact frame x0=dst,
x1=src, x2=8, copied=true, tail intact, and captured raw x0 printed
identical to dst. Its old `uint64_t` cdata equality comparison alone
returned false on this Switch LuaJIT; pointer comparison now uses exact
numeric addresses below 2^53. Thus 3 GP arguments and full x0 capture
are hardware-observed in one process, not just modeled. This test was
performed before the successful socket-service boot recorded below.

## Launderer x1 invariant (historical two-register experiment removed)

Ghidra's PseudoDisassembler over SDK `+0x76410` established
`ldr x1,[x0,#0x38]`, a branch on zero, x0 from `ctrl+0x50` and callee from
`ctrl+0x48`. The production fiber bridge therefore puts a **nonzero pointer**
in `ctrl+0x38` to its fake-context slot. The old `call1`/`call2` experiment
wrappers were deleted once the full GP/x0 bridge was hardware-confirmed.

RPC and FTP are bounded protocol engines run only in dedicated worker VMs,
over `launcher/socket.lua`'s typed SDK transport. The initial
`--serve` marker was only a deployment switch; current source starts network
by default after the first visible frame. The production suite was rewritten
after deleting experiment code; it retains independent Lua and Python tests
and cross-checks the runtime source fingerprint at every build. The first serving archive
`BL-fc1c9d2d-20261102T180122386013-25a00f.zip` was restored on console.
Live FTP log confirms nifm IP 192.168.131.151, socket pool initialized and
RPC :9026 / FTP :5000 / PASV :5001 ready. Host RPC actually returned `-> 4`
and `-> 42`. Host FTP PASV downloaded the log, uploaded a new Lua module,
read it back with byte-identical SHA, and RPC `require` executed that
FTP-uploaded module before removing it. This is **operational in one
process**, not merely a listener log: see
`work/balatro-payload/evidence/serve-fc1c9d2d-live/summary.md` for commands,
wire traces and outputs. Network request submission is nonblocking; there
is no restart-blocking crash latch.
The exact Balatro update NPDM (`work/balatro-upd/exefs/main.npdm`), parsed by
`tools/npdm_parse.py --sac-only`, grants both `bsd:u` and `nifm:u` in its
49-service ACI0 SAC. Independent live host clients subsequently verified
both socket services; the ACL alone had not proven runtime success.

**Retraction:** the old assertion that SDL/LÖVE workers cannot call nnSdk
came from direct LuaJIT FFI calls, which also abort on main because the call
stub is missing. Thread affinity was never isolated.

**First attempted worker run crashed, but before any worker native call.**
`work/balatro-payload/evidence/thread-174357/summary.md` links the 17:44:13
JKSV backup to Atmosphère's 17:43:57 crash report. Main SDK RNG produced two
changed one-byte outputs and intact canaries. The worker reported an invalid
`Thread:start(...)` SDK-base argument, then its `love.filesystem.append`
triggered `nn::fs::CommitSaveData` failure -> `nn::diag::Abort`, result
`0x327202`. Its GCfunc/zero/SDK tests never ran. The corrected worker obtains
the SDK base from a channel and makes **no worker filesystem writes**; main
persists phase breadcrumbs and grants the worker zero-gadget step before
its SDK RNG step, only after observing the live zero dispatch oracle.

**Corrected worker test: one successful instance.**
`work/balatro-payload/evidence/thread-175107/summary.md` records the
17:51:07 backup with exact installed fingerprint `2ea597e3`: main RNG changed
2/2 bytes; worker's `love.filesystem.getInfo` GCfunc layout matched; the
worker zero-gadget MATCH was logged and acknowledged before SDK access;
worker RNG changed 2/2 bytes (`a5>d9`, `5a>2c`) with bytes 1–3 intact; main
phase ended `worker:done`. No new Atmosphère crash report appeared. Thus
**VM-dispatched one-pointer nnSdk RNG calls can execute in a LÖVE worker**
in this one process; blanket SDL-thread incompatibility is false. This is
not replication across two ASLR instances and does not establish direct
LuaJIT FFI or socket-service access from a worker. The fiber bridge's separate
main-state memcpy evidence establishes 3 GP arguments and x0 return; worker
network access still has not been exercised.

## Current interface and portability boundary

`love.ffi.declare(ret, args, address)` is the primary native-call surface;
`love.ffi.invoke(target, args)` is a compatibility shim taking an argument
**table** over the same hardware-confirmed bridge. `ffi.new`, `ffi.cast` and
`ffi.cdef` are delegated without
mutating LuaJIT's `ffi` module. Directly *calling* cdata function pointers
still aborts on this Switch 1 image. The bridge supports integer/pointer GP
arguments and scalar/pointer x0 returns, not FP/aggregate ABI classes or
unbounded stack arguments. Historical experiment modules were **deleted**,
not retained as an alternate implementation.

Network startup now runs **after an initial visible UI frame**. The top status
row shows an **UPTIME counter since boot** and the IP; installed Lua hashes
occupy an adaptive full-width grid. RPC/FTP connection, command and transfer
events appear in the evicting event viewport while the file log retains
history. The clock is uptime, not a wall time; there is no draw count or
permanent restart latch.
The protocols remain **unauthenticated** at the operator's request.
JKSV metadata has a zero account UID, and a restore intentionally
wipes game .jkr files; subsequent Lua changes use FTP/RPC without restores.

`SWITCH2.md` records the limit: same Switch 1 title image in Switch 2
compatibility mode is designed to fail closed on byte mismatch, but actual
Switch 2 execution, PAC/BTI behavior and SDK symbol interposition are not
hardware-tested. A separate native Switch 2 Balatro build needs its own
recovered profile; do not claim as-is support for that binary.

## Full-ABI bridge `launcher/native_call.lua` (2026-11-06) — offline-gated, not yet on hardware

**The missing stub is now proven by direct read, superseding the earlier
pattern inference.** In the exact 1.0.1f main NSO (`ea4822c0693642be…`),
`lj_cf_ffi_meta___call` is `main+0x460f0` (found from the ffi library's own C
function array in `.data+0x4fe4e0`/`+0x4fe598`, which only becomes readable
once relocations are read with `getByte` — ghidrakit's `getBytes(addr,
bytearray)` silently returns zeros and invalidated an earlier reading).
`lj_ccall_func` and `ccall_set_args` are inlined there, the CCallState is
built at `sp+0x60` (`func+0x00`, `spadj+0x08`, `nsp+0x0c`, `retref+0x0d`,
`fpr[]+0x18`, `gpr[]+0x98`), and `+0x46994 bl 0x7100056ef8` is its single
dispatch. **`main+0x56ef8` is eight bytes of `00000000` alignment padding**
between a `ret` at `+0x56ef4` and the next function at `+0x56f00`, with
exactly one xref — that `bl`. The symbol was linked bodiless onto padding, so
a cdata call executes `UDF #0` and kills the process rather than raising.
Ghidra: bookmark `BL-FFI-NOCALL@0x7100056ef8`, plate on `main+0x460f0`.

Also hard stubs, annotated: `lj_cf_ffi_load` (`main+0x50d50`, both exits raise
"no support for loading dynamic libraries for this OS") and `lj_ccallback_new`
(`main+0x2f160`, raises "no support for callbacks on this OS" because the
callback mcode page is never reserved). The NPDM allows no `CreateCodeMemory`
(0x4b), `ControlCodeMemory` (0x4c) or `SetProcessMemoryPermission`, and
`.text` is R-X, so neither patching that `bl` nor loading our own code is
available. `ldr:ro` is in the 49-service SAC but needs a Nintendo-signed NRR.

**What the new module does.** `launcher/native_call.lua` reimplements the dispatch from
SDK instructions and reaches it through the one supported hook: `main+0x46238`
looks up the ctype metamethod and, when the callee is not a function-pointer
cdata, **tailcalls the ctype's `__call`** (`+0x46240..+0x46278`). So a struct
cdata carrying an `ffi.metatype` `__call` never reaches `+0x46994`. The
callable surface is `fc.declare(ffi, victim, info, ret, args, address)`
returning a `bl_native_fn` cdata that is called like a function pointer.

The chain extends the proven fiber bridge by replacing its target with a
register-installing gadget pair (1.0.1f / 1.0.1o offsets, **byte-identical
gadgets in both builds**):

| role | 1.0.1f | 1.0.1o | contract |
| --- | --- | --- | --- |
| `ctx_restore` | `+0x56ee64` | `+0x5e17a4` | loads x2..x15, x18..x29, x30=ctx+0x100, **d0..d31**=ctx+0x110.., SP=ctx+0xf8, x0/x1=ctx+0x00, `mov sp,x16; ret` |
| `ctx_save` | `+0x56eef0` | `+0x5e1830` | counterpart; snapshots live x18/x29 once per process as the ctx template |
| `fiber_capture` | `+0x32d3c` | `+0x34db0` | `blr x22`/`blr x21`; `str x0,[x19,#0x10]`; frame 0x30 — integer/pointer/void returns |
| `fp_capture` | `+0x56aed8` | `+0x5ddd08` | `ldr x8,[x8,#0x30]; blr x8; mov w0,wzr; str d0,[x19]`; frame 0x30 — float/double returns |

`launder → fiber_switch → pop_gp(x0=&ctx) → ctx_restore → capture(target) →
pop_gp → fiber_switch → launder`. The restore gadget is the argument half of
the absent `lj_vm_ffi_call`: one instruction sequence sets every AAPCS64
argument register plus SP. The target is entered 16-byte aligned, and both
capture variants share frame 0x30, so one pop-window layout serves both.

**Supported:** ≤8 integer/pointer arguments, ≤8 float/double arguments, and
returns of void, integer (any width), pointer, float or double. This is a
strict superset of the previous bridge (8 GP, x0 only).

**Not supported, and why it is a property of the image:** stack-passed
arguments. Both capture gadgets pop their saved registers from
`[SP..SP+0x2f]`, exactly where AAPCS64 places the first stack arguments. A
census of **every** straight-line call-and-capture gadget in this SDK and in
main found none whose pop window begins above `[SP+0x10]`; the only
large-window candidate (`main+0x3515a4`, window 0x10, frame 0x70) writes its
result to a fixed LÖVE global. `declare()` therefore refuses a 9th GP or FP
argument rather than mis-marshalling it. Struct/union by value, hidden-x8
struct returns, varargs, long double and HFA aggregates are refused at
declare time. Nothing in the SDK surface we drive (nn::socket, nn::nifm,
nn::ssl) exceeds 8+8.

**Evidence status: offline only.** `test/test_ffi_call.py` (11 tests) checks
both exact SDK images for the gadget bytes at the offsets `launcher/offsets.lua`
names, decodes the restore gadget's loads instruction-by-instruction to prove
x0..x7/d0..d7/SP/LR/x18 coverage rather than trusting a comment, verifies the
`bl` at `+0x46994` really targets the zero padding, and replays the **actual**
Lua-constructed frames through every transition for both return classes and
five native return values, including SP alignment at the indirect call and the
second switch's destructive save over consumed ROP words.
`test/ffi_call_oracle.lua` (17 checks, run by the suite) cross-checks the
marshaller against **real ffi on desktop LuaJIT** — `pow`, `fmod`, `ldexp`,
`fabsf`, `abs`, `strlen`, `strchr`, `memcmp`, uint64 edge values — rebuilding
each argument from the register bits alone so a marshalling bug cannot be
masked. **No hardware run has been performed.** The first console step should
be `fc.snapshot()` alone (it exercises only the already-proven ≤8-GP path into
`ctx_save`), then a benign `double` call such as the SDK's own `pow`.

### Hardware run of the full-ABI bridge (2026-11-06, 1.0.1o, REPL-only)

Evidence: `work/balatro-payload/evidence/ffi-call-hw-20261106T132348Z/`
(summary, full `launcher_log.txt`, extracted breadcrumbs). Loaded with
`tools/balatro/repl_load.py` into the running main state; **nothing was
written to savedata** beyond the launcher's own log, so the console still
runs exactly the installed build.

**The dispatcher works, with the whole argument ABI.** Calling the SDK's own
`ctx_save` gadget as an ordinary 16-argument function makes the callee report
where each argument landed: `x0`=buffer, `x1..x7`=`0x11..0x77`,
`d0..d7`=`1.5..8.5`, `x18` preserved, SP 16-byte aligned — 26/26 checks.
Ground-truth returns: `pow(2,10)=1024`, `pow(3,4)=81` vs `pow(4,3)=64`
(d0/d1 ordering), `log2(1024)=10`, `sqrt(2)`, `fabs(-3.5)=3.5`,
`fmod(7.5,2)=1.5`, **`sqrtf(2.25)=1.5`** and **`fmodf(7.5,2)=1.5`** (float
args *and* float returns), `ldexp(3,4)=48` (mixed banks), plus `strlen`,
`memcmp`, `memset`, `strchr` and `memcpy` with pointer returns. 600 mixed
calls with GC steps, a full `collectgarbage("collect")`, then 2000 more
calls: no wrong results, no crash, title `state=serving`, `io_errors=0`, and
the existing `love.ffi.invoke` GP bridge still worked afterwards.

**Two defects of this LuaJIT build, found on hardware and now worked around
in `launcher/native_call.lua`:**

1. `0ULL` and friends are **not 64-bit literals**: they evaluate to a plain
   Lua number equal to the ordinal of that literal in the chunk
   (`return tostring(7ULL)` -> `"1"`; two literals -> `"0,1"`). All ULL/LL
   literals were removed; constants are built with `ffi.cast` + arithmetic.
2. **64-bit cdata equality is broken**: `ffi.cast("uint64_t",5) ==
   ffi.cast("uint64_t",5)` is false, while `<`, arithmetic and `tonumber`
   behave, and `a == a` still holds. This produced a false "context save
   returned nonzero". Comparisons now use `u64_eq`/`u64_is_zero` on 32-bit
   halves. (`launcher/native_call.lua` stores `0xdeadbeefULL` as a never-compared
   sentinel, so it is unaffected — noted, not changed.)

**Retraction of the planned callable surface.** The earlier claim that an
`ffi.metatype` `__call` is "the ONE supported hook" is wrong in practice.
The tailcall path at `main+0x46238..0x46278` does exist, but **any Lua
metamethod registered via `ffi.metatype` is fatal on this build**: a struct
cdata with a pure-Lua `__call` (`return 42 + a + b`, no native call at all)
killed the process, and so did `tostring()` on a metatype with a Lua
`__tostring` — breadcrumbs `[ffitest] STEP D` and `[mmprobe] -> tostring`
are the last lines before each crash, with the preceding `cdef`/`metatype`/
construction steps logged as successful. Same family as defect 2: this
port's cdata metamethod dispatch is unreliable. `declare()` therefore
returns a **plain Lua closure**, and the module now contains no
`ffi.metatype` or `ffi.cdef` call (asserted by both test suites).

**Target resolution lesson.** A `log2` crash was target choice, not the
bridge: `main`'s GOT slot still held an unresolved lazy stub (`pow` and
`log2` both read `0x72613786e0`, outside the SDK) because the game calls
`pow` but never `log2`. Using the SDK export RVA (`sdk_base + 0x543fb0`)
returned 10 immediately. Resolve native targets from measured SDK export
RVAs, not from main's GOT, unless the slot has been observed bound.

Not replicated across a cold boot / second ASLR instance yet, and not
installed.

### Root cause of all four LuaJIT defects (2026-11-06)

One cause, proven at instruction level in Ghidra (lane `luajit-vm`; labels
`lj_vm_asm_begin`, `lj_bc_ofs`, `lj_vm_cont_dispatch`; bookmark category
`BL-LUAJIT-NOFFI`), full write-up in
[`docs/luajit-build-defects.md`](luajit-build-defects.md):

**The VM was generated by `buildvm` with the DynASM `FFI` conditional OFF,
while the C library was compiled with `LJ_HASFFI=1`.** Everything inside
`.if FFI` in `vm_arm64.dasc` is therefore missing from the interpreter, while
the C code that calls it is present and reachable. `JIT` is off the same way.

- `lj_bc_ofs` (`const uint16_t[97]` at `0x710041181a`, offsets from
  `lj_vm_asm_begin` = `0x71000538b0`) **validates itself**: every JIT-only
  opcode collapses onto its neighbour, and so does the one FFI-only opcode —
  `KSTR=3496`, **`KCDATA=3540`, `KSHORT=3540`**. The shared handler is
  upstream `BC_KSHORT` verbatim (`sxth w28,w28; add x8,x28,x24; str …`), so a
  64-bit literal loads its own KGC constant index as a number. That is the
  `0ULL` defect, exactly.
- `->vm_ffi_call`'s label is emitted *outside* `.if FFI` while its body is
  inside, so the symbol resolves to the next address with no code — the eight
  bytes of padding at `main+0x56ef8`.
- `BC_ISEQV` lost the three-instruction cdata check
  (`cmn #-LJ_TCDATA` / `ccmn … #4,ne` / `beq ->vmeta_equal_cd`): at
  `+0x53ad8` `asr x8,x0,#0x2f` is followed directly by `cmp x0,x2`. cdata
  equality never reaches `lj_meta_equal_cd` and degrades to comparing boxed
  pointers, then a table/userdata-only `__eq` path.
- `->cont_dispatch` (`main+0x55a64`) lost **both** FFI guards
  (`cmp CARG1,#1` and `bls >1`), so it reaches `br x0` with the continuation
  value `lj_meta_tailcall` installs — `LJ_CONT_TAILCALL == 0` — and branches
  to address 0. Every C-function-to-Lua metamethod tailcall is instant death:
  `ffi_meta___call`, `ffi_meta___tostring`, `ffi_pairs`, `lj_carith_meta`
  (all cdata arithmetic/comparison), and `ffi_index_meta` when `__index` is a
  **function**.

**Model predictions, verified on console** (`[model]` breadcrumbs): table
`__tostring`/`__call`/`__index`-function all work, because `lj_cf_tostring`
is `LJLIB_ASM` and its `FFH_TAILCALL` is handled by `->fff_fallback`'s own
`bne ->vm_call_tail`, which is not FFI-conditional. And
`ffi.metatype(ct, {__index = <table>})` works **including methods** (field
`7`, constant `42`, `o:m()` -> `METHOD_OK`), because `ffi_index_meta` only
tailcalls when the metamethod is a function and resolves a table via
`lj_meta_tget` in C.

**Workaround shipped:** `launcher/native_call.lua` gained `M.metatype(ffi, ctype, mt)`
plus `M.FATAL_METAMETHODS`, which refuses every shape that would reach
`lj_meta_tailcall` (a Lua `__call`/`__tostring`/`__pairs`/`__len`/`__concat`,
any arithmetic or comparison metamethod, and a function `__index`/
`__newindex`) with a Lua error naming the mechanism, and passes through the
one safe shape. Verified on hardware (`[guard]` breadcrumbs): four refusals
raised as errors, and a table `__index` metatype produced a live object with
working methods. `u64_eq`/`u64_is_zero` remain the workaround for the broken
cdata equality (`native == : false`, `fc.u64_eq: true`, same run).
