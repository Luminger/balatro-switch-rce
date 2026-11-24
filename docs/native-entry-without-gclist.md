# A native-call entry that borrows nothing from the collector

**Status: built, measured on hardware, and REJECTED. 3-5% slower than the
shipped path, for a worse failure mode.** Kept because the question has
come up twice and this closes it with numbers rather than argument.

Measured 2026-11-24 against a Switch 2 running the Balatro Switch 1
cartridge in compatibility mode, launcher build `2835d06c`, image
`1.0.1o-FULL`, sdk base `0x1089783000`, LuaJIT 2.1.0-beta3. All console
observations below are read-only or plain Lua unless stated.

## Why

`launcher/jank_ffi.lua` enters native code by hijacking `BC_FUNCC` and
borrowing `[L+0x18]`, which is `gclist` - a field the collector writes. That
borrow is the only reason the GC-policy layer exists: the `restore`/`caller`
policies, the `collectgarbage("isrunning")` probe, the parked coroutine, and
the rule that the borrow window must contain no allocation. The question is
whether the same control transfer can be had without touching anything the
collector owns.

## The `lua_State` layout, confirmed live

A static recovery of the allocator path predicted a 0x60-byte object; a
parked coroutine at `L=0x23c89d5860` confirmed every field:

| offset | field | observed |
|---|---|---|
| 0x00 | `nextgc` | `0x23c8b20b40` |
| 0x08 | packed `marked`/`gct`/`dummy_ffid`/`status` | `0x…01010602`, `gct=6` (thread) |
| 0x10 | `glref` | `0x23c8241060` |
| 0x18 | `gclist` | `0xffffffff00000000` |
| 0x20 | `base` | `0x23c92670b0` |
| 0x28 | `top` | `0x23c92670b0` (equal to base when suspended) |
| 0x30 | `maxstack` | `0x23c92671b8` |
| 0x38 | `stack` | `0x23c9267080` |
| 0x40 | `openupval` | 0 |
| 0x48 | `env` | `0x23c822f000` |
| 0x50 | `cframe` | 0 |
| 0x58 | `stacksize` | `0x2f` |

The object ends at 0x60. Anything at `L+0x60` and beyond belongs to another
allocation.

## Three negatives, so nobody repeats them

**`L+0x60` is a neighbouring interned string, not spare heap.** A gadget
`ldr x0,[x0,#0x80]; br x0` exists in 1.0.1f main and looks ideal, but the
slot is outside the object. Reading the neighbourhood of a parked coroutine:

    L+0x60 = 0x7a7f4d1ecac8f000
    L+0x68 = 0x0000001003ff0b02   <- same header shape as L+0x08
    L+0x78 = 0x6761747300000000   <- "stag"

So `L+0x60` is that string's `nextgc`. Writing it corrupts a field the
collector traverses - strictly worse than `gclist`. Another string starts at
`L+0xc0`.

**Grooming cannot place memory we own after the state.** Allocate a
coroutine, then immediately a cdata buffer, and measure the delta: 0 of 6
for a 0x400 buffer (consistently 3-9 MB *before* the state), and 0 of 40
each for 0x40, 0x50, 0x60 and 0x70. LuaJIT segregates allocations by size
class and type, so a cdata payload and a `lua_State` never come from the
same region. 166 attempts, no adjacency.

**The dead part of a suspended thread's stack is zeroed by the collector.**
A value in `[base+0]` - above `top` - is gone after one
`collectgarbage("collect")`, while the same value in `[base-3]` survives two
collections plus churn. Anything the mechanism relies on must be a LIVE
slot.

## What does work

A live stack slot of a coroutine we own:

- the collector traverses it as a `TValue` and never rewrites it;
- a Switch heap address has high bits that do not form a GC64 type tag, so
  our pointer reads as a harmless double rather than as a reference;
- we write no VM field at all - only a slot of a coroutine we created.

Measured, writing our own anchored `ffi.new("uint64_t[16]")` block into the
bottom slot:

    ctrl=0x2ba403b5b0  stack=0x2ba3e8f380
    before: [stack+0] = 0xfffc802ba4e1d000   (the coroutine function, tagged)
    after:  [stack+0] = 0x0000002ba403b5b0
    GC1:    [stack+0] = 0x0000002ba403b5b0   survived
    GC2:    [stack+0] = 0x0000002ba403b5b0   survived, stack did not move

Three collections, 20,000 allocations of churn, byte-exact, coroutine still
suspended.

## The gadget corpus

A capstone scan over both SDK texts (`.text` 0x601a40 for 1.0.1o,
0x5e78e0 for 1.0.1f), 4 M aligned instruction starts.

Shape `ldr x0,[x0,#IMM]` with x0 surviving as the data pointer, 1-3 further
indirections, ending in `br`: **67 candidates with IMM >= 0x60**, of which
five IMM values exist in both images (`0x60`, `0x70`, `0xd0`, `0x170`,
`0x1b10`). All of them are unusable for the reason above - the memory at
those offsets is not ours and cannot be made ours.

Shape reaching a stack field (`base` 0x20, `top` 0x28, `maxstack` 0x30,
`stack` 0x38) and branching through what it finds there: many, including

    1.0.1o +0x197e54 / 1.0.1f +0x18e448
        ldr x8,[x0,#0x20]   ; x8 = L->base
        ldr x3,[x8]         ; x3 = slot 0
        br  x3

which is the only two-load form in both images, and the three-load family

    1.0.1o +0x189ec4 (and +0x189ee4, +0x189f04, +0x18a104, +0x18a2e8, ...)
        ldr x0,[x0,#0x38]   ; x0 = L->stack
        ldr x8,[x0]         ; x8 = [stack+0] = OUR ctrl
        ldr x3,[x8,#0x40]   ; x3 = callee, from our own block
        br  x3

The displacement in the third load varies across the family (0x28, 0x30,
0x38, 0x40, 0x48, 0x50, 0x68, 0x70, 0x80, 0x88), so the control block's
layout can be chosen to match a gadget rather than the reverse.

## The assembled mechanism

1. Park a coroutine. `coroutine.yield(a)` leaves the yielded value in
   `[base+0]`, but that slot is dead and gets zeroed; use `[stack+0]`.
2. Write the ctrl pointer into `[stack+0]`. Durable across GC, proven above.
3. Point a hijacked `GCfunc.f` at the three-load gadget.
4. At the callee: **x8 = ctrl**, x3 = the chain's first gadget, x0 =
   `L->stack`.

No collector interaction anywhere, so the GC-policy layer becomes
unnecessary rather than merely safer.

## It works. All of it.

Assembled and run on hardware, 1.0.1o. The missing hop turned out not to be
needed: after `E` the register x0 still holds `L->stack`, and the EXISTING
thunk's first instruction is `ldr x0,[x0,#0x18]` - so it reads stack slot 3
instead of `gclist`, and the whole shipped chain follows unchanged. No
veneer gadget was required (a scan for both `mov x0,xN` forwarders and a
ctrl-ends-in-x0 variant returned zero of each).

Measured, in order:

1. **Entry executes.** `ctrl+0x38` came back zero after the call, which only
   `launder`'s `str xzr,[x19,#0x38]` writes - so the hardware followed our
   slot 0, our hop block, our slot 3, our vtable, and returned cleanly
   through BC_FUNCC's result handling.
2. **Observable native effect with controlled registers.** With a
   `str x1,[x0]; ret` callee, the hardware wrote a value we chose to an
   address we chose: `[ctrl+0x60] = 0x5eed`.
3. **Concurrent with the collector.** 40/40 calls with `collectgarbage`
   stepping and never stopped; later 100/100 in a soak.
4. **The real chain agrees.** `memcpy(dst, src, 16)` - three GP arguments
   and a pointer return - through the shipped `construct`/fiber/ctx/capture
   path with only the entry seam swapped: same answer, same return pointer.

## Cross-version availability

Exactly one new offset is needed, and it is byte-identical and unique in
both images - so it belongs in the shared signature library with no
per-profile override:

    entry E   1.0.1o +0x193914   1.0.1f +0x189ec4
              001c40f9 080040f9 032140f9 60001fd6   (1 occurrence each)

Everything else it uses is already declared for both profiles. `launder` and
`fiber_capture` differ between builds, which is what `offsets.lua` already
records as the two recompiled gadgets.

## Verdict: do not adopt

The expectation was that skipping the per-call `collectgarbage` stop and
restart would make this faster. It does not:

| run | shipped | stack-slot | delta |
|---|---|---|---|
| 1 | 58.4 us/call | 61.5 us/call | +3.1 us (5%) |
| 2 | 58.8 us/call | 60.5 us/call | +1.7 us (3%) |
| 3 | 54.8 us/call | 57.5 us/call | +2.8 us (5%) |

50 calls per measurement, zero failures either way. The stop/restart costs
less than the extra hop plus two slot writes and a fresh `L->stack` read per
call. That removes the performance argument entirely.

What would be left is deleting the policy layer - about 60 lines - against
about 25 added. Not worth it on its own, and the exchange of invariants is
unfavourable:

* the borrow window's "no allocation" rule goes away, but slot 3's position
  is frame-shape dependent (`base - stack` ranged 6 to 11 across coroutine
  bodies), so it must be read per call and can never be cached;
* the failure modes are not comparable. A policy violation today is
  REFUSED with a message. If slot 3 ever holds something else, the thunk
  loads a wrong pointer and branches to it - a wild jump at native speed.

So: keep the `gclist` borrow and the GC policy. The reproducer is
`test/hardware/native-entry-worth-it.lua`.

## Operational lessons, paid for

* **SDK `.data` is not writable from inside the process**, even though the
  NSO segment table marks it `rw`. A store to `sdk+0xb00000` killed the
  title. The flag is the image's intent, not Horizon's mapping.
* **A test must not mutate launcher-global state.** An earlier version of
  the worth-it test set the GC policy to `"caller"` to demonstrate the
  shipped path refusing a call; the chunk was aborted before restoring it,
  and every later service rebind failed with
  `bl/sync.lua:118: GC policy "caller" but the collector is running`. A
  main-target eval can be cut off, so a chunk that needs a restore to be
  correct is already wrong.
* **An eval chunk runs in a sandboxed environment** that reads through to
  `_G` but does not write into it, so a global cannot carry a parameter
  into a pushed chunk. Substitute into the source instead.
* Gate every gadget byte-for-byte before branching to it. That caught a
  hand-assembled encoding error for `E` before anything jumped to it.
