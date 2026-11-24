# Two VM behaviours that cost me three wrong readings

Working notes, 2026-11-24, console `2835d06c` / image `1.0.1o-FULL`,
LuaJIT 2.1.0-beta3. Both of these produced *plausible but wrong* numbers
over RPC, which is the dangerous kind.

## `tonumber` on a 64-bit cdata silently rounds away the low bits

    local u = ffi.cast("uint64_t*", buf)[0]   -- 0x1122334455667711
    ("%016x"):format(tonumber(u))             -- 1122334455667700

`tonumber` converts through a double, so anything above 2^53 loses its low
bits. Three times in one session this made a correct memory read look like a
corrupted one: a sentinel written as `…7788` read back as `…7800`, and a
byte store of `0x11` appeared to have landed as `0x00`.

Consequences for anything that reports addresses over RPC:

- never compare two 64-bit values via `tonumber`; compare the formatted
  halves, or compare the cdata directly;
- an address printed through `tonumber` is accurate to 53 bits, which is
  fine for a Switch user-space pointer (39 bits) but NOT for a value that
  carries data in its low byte, such as a tagged `TValue` or the `block | 7`
  thread pointer;
- `launcher/bytes.lua` is already safe here: it builds and reads 64-bit
  values byte-wise rather than through `tonumber`.

## `==` on two 64-bit cdata values is unreliable

This one is already recorded in `docs/luajit-build-defects.md` and in a
comment in `native_call.lua`, but it is worth repeating here because it
nearly made me believe I had left a console's `love.graphics.present`
hijacked: comparing the saved function pointer against the restored one
with `==` reported a mismatch that did not exist. Compare the formatted
halves instead.

## A 64-bit literal assignment does not take

    local bits = ffi.new("uint64_t[1]")
    bits[0] = 0x1122334455667788ULL
    ("%016x"):format(tonumber(bits[0]))       -- 0000000000000005

Not a rounding artefact - the stored value is 5. This is the same root cause
as the missing `lj_vm_ffi_call`: the VM was generated with the DynASM FFI
conditional off, so the fast paths for 64-bit cdata arithmetic and
assignment are absent, and what runs instead is wrong rather than slow. See
`docs/luajit-build-defects.md` for the catalogued cases.

Build a pattern byte-wise instead:

    local buf = ffi.new("uint8_t[8]")
    for i = 0, 7 do buf[i] = byte[i] end
    local value = ffi.cast("uint64_t*", ffi.cast("uintptr_t", buf))[0]

Nothing in the launcher uses a `ULL` literal today. Anything pushed as a
payload should avoid them too.
