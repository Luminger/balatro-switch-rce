-- Full-ABI native calls: the lj_vm_ffi_call this title does not have.
--
-- WHY THIS EXISTS
--
-- Balatro's LuaJIT 2.1.0-beta3 build has a COMPLETE ffi call path except its
-- final dispatch. In the exact 1.0.1f main NSO (sha ea4822c0693642be...):
--
--   lj_cf_ffi_meta___call = main+0x460f0, with lj_ccall_func and
--   ccall_set_args inlined. It marshals every argument class correctly into
--   a CCallState at sp+0x60 (func+0x00, spadj+0x08, nsp+0x0c, retref+0x0d,
--   fpr[]+0x18, gpr[]+0x98), sets cts->cb.slot = ~0u at +0x46984, and then:
--
--       +0x46994   bl 0x7100056ef8        <- lj_vm_ffi_call
--
--   main+0x56ef8 contains 00000000 00000000: eight bytes of alignment
--   padding between a `ret` at +0x56ef4 and the next function at +0x56f00.
--   The symbol was linked bodiless onto padding. It has exactly ONE xref,
--   that bl. So a cdata function-pointer call executes UDF #0 and kills the
--   process - it does not raise a Lua error. ffi.load and ffi callbacks are
--   likewise hard stubs ("no support for loading dynamic libraries for this
--   OS" / "no support for callbacks on this OS"), and .text is R-X with no
--   CreateCodeMemory/ControlCodeMemory/SetProcessMemoryPermission in the
--   NPDM, so neither patching that bl nor loading our own code is possible.
--
-- WHAT THIS MODULE DOES INSTEAD
--
-- It reimplements the missing dispatch out of instructions the SDK already
-- contains, and exposes it as ordinary Lua functions (see declare() at the
-- bottom). An earlier design returned callable cdata via ffi.metatype; that
-- is NOT usable on this build, because any Lua metamethod registered through
-- ffi.metatype kills the process here. Hardware-measured, see declare().
--
-- THE CHAIN (all gadget bytes are preflighted before any transfer)
--
--   launder(ctrl) -> fiber_switch: saves the CURRENT live launder frame to
--     ctrl+SAVED, pivots to the heap fake frame F, ret to pop_gp with SP=P
--   pop_gp@P:     x0 = &ctx, ret to ctx_restore
--   ctx_restore:  x0..x7 and d0..d7 = the marshalled arguments, x8/x19/x21/x22
--                 = capture-gadget inputs, SP = S0, LR = the capture gadget;
--                 ret enters it. THIS is the argument half of vm_ffi_call:
--                 one gadget sets every AAPCS64 argument register and SP.
--   capture:      calls the target, stores the raw return (x0 or d0) into
--                 ctrl+RESULT, pops [S0..S0+0x30], SP=Q, ret to pop_gp
--   pop_gp@Q:     x0/x1 = the two fiber slots, ret to fiber_switch
--   fiber_switch: restores the live SAME-INVOCATION launder frame; launder
--                 zeroes BC_FUNCC's result count and returns.
--
-- Two capture variants, selected by the declared return class, both frame
-- 0x30 so they share one pop-window layout:
--   integer/pointer/void: fiber_capture  `blr x22|x21; str x0,[x19,#0x10]`
--   float/double:         fp_capture     `ldr x8,[x8,#0x30]; blr x8;
--                                         mov w0,wzr; str d0,[x19]`
--
-- SUPPORTED / NOT SUPPORTED
--
--   yes: up to 8 integer/pointer arguments (x0..x7)
--        up to 8 float/double arguments (d0..d7)
--        return void, integer (any width), pointer, float, double
--   no:  stack-passed arguments. Both capture gadgets pop their saved
--        registers from [SP..SP+0x2f], which is exactly where AAPCS64 puts
--        the first stack arguments, so the two uses collide. A census of
--        every straight-line call-and-capture gadget in this SDK and in main
--        found no variant whose pop window starts above [SP+0x10], so this
--        is a property of the image, not an omission. Nothing in the SDK
--        surface we drive (nn::socket, nn::nifm, nn::ssl) exceeds 8+8.
--   no:  struct/union by value, hidden-x8 struct returns, varargs,
--        long double, SIMD/HFA aggregates. All are rejected at declare time.
--
-- THE CONTEXT TEMPLATE IS ZERO, and that is measured, not assumed.
--
-- This module used to call the SDK's context SAVE gadget once per process
-- through the <=8-GP bridge, on the theory that the callee needs the live
-- x18 ("platform register") and a plausible x29. That theory was wrong for
-- this SDK: a census of its code shows x18 is allocated by the compiler as
-- an ordinary scratch register (`sxtw x18,w8`, `ror x18,x18,#0xe` inside
-- crypto routines, 2854 real register references), so no callee can expect
-- an incoming value -- Horizon reaches TLS through tpidrro_el0, not x18.
-- Confirmed on console by zeroing the whole template and asking the callee
-- itself: ctx_save reported x18 == 0, and strlen, pow, strdup (which
-- allocates) and snprintf all returned correct results anyway.
--
-- Every other register the template could supply is either callee-saved
-- (the target preserves it) or scratch, and the launder frame is restored
-- from the live stack by the second fiber switch regardless. So the ctx is
-- zero-filled and only the argument and control fields are written.
--
-- M.snapshot() is kept as an opt-in diagnostic: it still exercises the
-- <=8-GP bridge end to end and fills the template with real register
-- values, which is useful as a canary on a new image, but no call path
-- requires it.

local jank_ffi = require("launcher.jank_ffi")
local offsets = require("launcher.offsets")

local M = {}

-- SDK context block, as the save/restore pair itself lays it out.
M.CTX = {
    ---@param n integer general-purpose register number, 0..30
    ---@return integer offset byte offset of x_n in the block
    X = function(n) return 8 * n end,
    SP = 0xf8, LR = 0x100,
    ---@param n integer floating-point register number, 0..7
    ---@return integer offset byte offset of d_n in the block
    D = function(n) return 0x110 + 8 * n end,
    SIZE = 0x210,
}

-- Control-block and fake-frame geometry. These were the GP bridge's layout
-- constants; that module is gone and this is now the only native-call
-- implementation, so they live here.
M.layout = {
    RESULT = 0x10,                          -- capture gadgets store here
    SAVED  = 0x120,                         -- first fiber switch writes the live SP
    FAKE   = 0x128,                         -- fake fiber context slot
    FAKE_FRAME_SIZE = 0xf0,                 -- DispatchFiberContext's frame
    FP_SLOT = 0x180,                        -- x8 for fp_capture; target at +0x30
    STACK_SIZE = 0x20100,
    CAPTURE_FRAME = 0x30,                   -- both capture gadgets
}

-- TWO DEFECTS OF THIS EXACT LUAJIT BUILD, both measured on console and both
-- fatal to the obvious spellings, so everything below avoids them:
--
--   1. 64-BIT LITERALS DO NOT WORK. `0ULL` evaluates to a plain Lua *number*
--      whose value is the ordinal of that literal in the chunk (the first
--      `<n>ULL` in a chunk yields 0, the second 1, ...), with type "number".
--      Verified: `return tostring(7ULL)` -> "1"; two literals -> "0,1".
--      So no ULL/LL literal may appear anywhere in launcher code; build
--      64-bit constants with ffi.cast and arithmetic instead.
--   2. 64-BIT CDATA EQUALITY IS BROKEN. `ffi.cast("uint64_t",5) ==
--      ffi.cast("uint64_t",5)` is FALSE, while `<`, arithmetic and tonumber
--      all behave. Reference equality (`a == a`) still holds, so a stale
--      comparison silently reads as "different". Compare 64-bit values
--      through u64_eq/u64_is_zero below, or via tonumber when the value is
--      an address below 2^53.
--
-- (A ULL literal used as a never-compared sentinel is harmless, which is how
-- one survived in this tree for a while. There are none left.)

local U32 = 4294967296

---@param ffi table
---@param v any number or 64-bit cdata
---@return number? high the top 32 bits, nil if v does not convert
local function u64_hi(ffi, v)
    return tonumber(ffi.cast("uint32_t", ffi.cast("uint64_t", v) / U32))
end

---@param ffi table
---@param v any number or 64-bit cdata
---@return number? low the bottom 32 bits, nil if v does not convert
local function u64_lo(ffi, v)
    return tonumber(ffi.cast("uint32_t", ffi.cast("uint64_t", v)))
end

---@param ffi table
---@param a any number or 64-bit cdata
---@param b any number or 64-bit cdata
---@return boolean equal compared halfwise, because cdata == cdata is broken
local function u64_eq(ffi, a, b)
    return u64_hi(ffi, a) == u64_hi(ffi, b) and u64_lo(ffi, a) == u64_lo(ffi, b)
end

---@param ffi table
---@param v any number or 64-bit cdata
---@return boolean zero
local function u64_is_zero(ffi, v)
    return u64_hi(ffi, v) == 0 and u64_lo(ffi, v) == 0
end

M.u64_eq, M.u64_is_zero = u64_eq, u64_is_zero

-- Pre-seeded into the result slot so a chain that never reached the target is
-- distinguishable from one that did. Both capture gadgets store
-- unconditionally, so only a missed call leaves this intact. It must be a
-- value a real callee is vanishingly unlikely to return, which 0xdeadbeef is
-- not: that is a plausible 32-bit integer result. Built arithmetically
-- because of defect 1 above.
M.SENTINEL_HI, M.SENTINEL_LO = 0xbadc0ffe, 0xe0ddf00d

local sentinel_cached = nil
---@param ffi table
---@return any sentinel the 64-bit sentinel, cached after the first build
local function sentinel(ffi)
    -- A fixed 64-bit constant, but building it costs a cast and two
    -- arithmetic ops on cdata every time it is asked for, and it is asked
    -- for on every call. M.reset() clears it along with the arena.
    if not sentinel_cached then
        sentinel_cached = ffi.cast("uint64_t", M.SENTINEL_HI) * U32 + M.SENTINEL_LO
    end
    return sentinel_cached
end
M.sentinel = sentinel

-- Complete consumed instruction ranges. Byte-identical in 1.0.1f and 1.0.1o.
-- The gadgets this chain consumes. offsets.lua holds the accepted byte
-- encodings for each (M.signatures) and every profile holds the address
-- where its own image keeps them, so a gadget that was recompiled between
-- builds widens the list there instead of loosening the gate here.
M.CHAIN = { "ctx_restore", "ctx_save", "fp_capture", "fiber_switch",
            "fiber_pop_gp", "thunk_ptr", "fiber_capture", "launder" }

-- ---------------------------------------------------------------- type model
-- One classified declared type: which register bank the value travels in,
-- how wide it is, and the spelling it was declared with. The KIND templates
-- below carry only the first three fields; classify() adds the spelling and
-- M.compile adds the register assignment.
---@class launcher.native_call.type
---@field class "gp"|"fp"|"void" register bank; void is a return type only
---@field size integer? width in bytes, absent for void
---@field signed boolean? integer signedness, absent for fp and void
---@field bool boolean? the "bool" spelling, marshalled to 0 or 1
---@field ptr boolean? a pointer spelling: one GP word whatever the referent
---@field ctype string? normalised spelling, absent on the KIND templates
---@field reg integer? bank-relative register index, assigned by M.compile
---@field path "int"|"fp"? capture variant, set on a plan's return type only

-- Explicit, not inferred: an argument whose class we cannot name is refused
-- rather than guessed into the wrong register bank.
---@param size integer width in bytes
---@param signed boolean
---@return launcher.native_call.type
local GP = function(size, signed) return { class = "gp", size = size, signed = signed } end
---@param size integer width in bytes: 4 for float, 8 for double
---@return launcher.native_call.type
local FP = function(size) return { class = "fp", size = size } end

local KIND = {
    ["void"]           = { class = "void" },
    ["bool"]           = { class = "gp", size = 1, signed = false, bool = true },
    ["char"]           = GP(1, true),
    ["signed char"]    = GP(1, true),
    ["unsigned char"]  = GP(1, false),
    ["short"]          = GP(2, true),
    ["unsigned short"] = GP(2, false),
    ["int"]            = GP(4, true),
    ["unsigned"]       = GP(4, false),
    ["unsigned int"]   = GP(4, false),
    ["long"]           = GP(8, true),
    ["unsigned long"]  = GP(8, false),
    ["long long"]      = GP(8, true),
    ["unsigned long long"] = GP(8, false),
    ["int8_t"]   = GP(1, true),  ["uint8_t"]  = GP(1, false),
    ["int16_t"]  = GP(2, true),  ["uint16_t"] = GP(2, false),
    ["int32_t"]  = GP(4, true),  ["uint32_t"] = GP(4, false),
    ["int64_t"]  = GP(8, true),  ["uint64_t"] = GP(8, false),
    ["intptr_t"] = GP(8, true),  ["uintptr_t"]= GP(8, false),
    ["size_t"]   = GP(8, false), ["ssize_t"]  = GP(8, true),
    ["ptrdiff_t"]= GP(8, true),
    ["float"]  = FP(4),
    ["double"] = FP(8),
}

local REFUSED = {
    ["long double"] = "long double is not supported by this bridge",
    ["..."] = "variadic calls are not supported by this bridge",
}

-- A declared type is either a name in KIND, or a pointer spelling (trailing
-- '*'), which is always one GP register regardless of referent.
---@param spec any the declared spelling; anything but a string is refused
---@param what string what to call it in an error message
---@return launcher.native_call.type
local function classify(spec, what)
    if type(spec) ~= "string" then
        error(("%s: type must be a string, got %s"):format(what, type(spec)), 0)
    end
    local t = spec:gsub("^%s+", ""):gsub("%s+$", ""):gsub("%s+", " ")
    if REFUSED[t] then error(("%s: %s"):format(what, REFUSED[t]), 0) end
    if t:find("%*$") then
        return { class = "gp", size = 8, signed = false, ptr = true, ctype = t }
    end
    local k = KIND[t]
    if not k then
        error(("%s: unsupported type %q (struct/union by value, vectors and "
               .. "aggregates are refused; pass a pointer instead)"):format(what, t), 0)
    end
    local out = { class = k.class, size = k.size, signed = k.signed,
                  bool = k.bool, ctype = t }
    return out
end

-- What a caller declares, before classification: ctype spellings only.
---@class launcher.native_call.signature
---@field ret string? return ctype spelling; "void" when omitted
---@field args string[]? argument ctype spellings, in declaration order

-- A compiled signature. Classification and register assignment are resolved
-- once here, not per call.
---@class launcher.native_call.plan
---@field ret launcher.native_call.type with .path naming the capture variant
---@field args launcher.native_call.type[] each with its .reg assigned
---@field ngp integer integer/pointer arguments, at most 8
---@field nfp integer float/double arguments, at most 8
---@field n integer total arguments, which marshal() enforces exactly

-- compile{ret=..., args={...}} -> a frozen plan, with register assignment
-- resolved once at declare time rather than per call.
---@param sig launcher.native_call.signature
---@return launcher.native_call.plan
function M.compile(sig)
    assert(type(sig) == "table", "signature must be a table")
    local ret = classify(sig.ret or "void", "return type")
    local args, ngp, nfp = {}, 0, 0
    local raw = sig.args or {}
    assert(type(raw) == "table", "signature.args must be a table")
    for i = 1, #raw do
        local a = classify(raw[i], ("argument #%d"):format(i))
        if a.class == "void" then
            error(("argument #%d: void is not an argument type"):format(i), 0)
        end
        if a.class == "gp" then
            if ngp >= 8 then
                error(("argument #%d: more than 8 integer/pointer arguments "
                       .. "would need stack slots, which collide with the "
                       .. "capture gadget's register pops"):format(i), 0)
            end
            a.reg = ngp; ngp = ngp + 1
        else
            if nfp >= 8 then
                error(("argument #%d: more than 8 floating-point arguments "
                       .. "would need stack slots, which collide with the "
                       .. "capture gadget's register pops"):format(i), 0)
            end
            a.reg = nfp; nfp = nfp + 1
        end
        args[i] = a
    end
    if ret.class == "fp" then
        -- fp_capture derives the callee from [x8+0x30] and zeroes w0, so the
        -- integer return is unavailable on that path (and vice versa).
        ret.path = "fp"
    else
        ret.path = "int"
    end
    return { ret = ret, args = args, ngp = ngp, nfp = nfp, n = #args }
end

-- ------------------------------------------------------------- marshalling
-- Conversion goes through a real ctype box so LuaJIT performs the documented
-- Lua->C conversion (including cdata/number/boolean handling), and we only
-- read back the raw bits.
local boxes = {}

---@param ffi table
---@param ctype string a boxable ctype spelling
---@return table box { arr = ctype[1], u8 = uint8_t* view of it }, cached
local function box_for(ffi, ctype)
    local b = boxes[ctype]
    if not b then
        local ok, made = pcall(ffi.new, ctype .. "[1]")
        if not ok then error(("cannot box type %q: %s"):format(ctype, tostring(made)), 0) end
        b = { arr = made, u8 = ffi.cast("uint8_t*", made) }
        boxes[ctype] = b
    end
    return b
end

---@param ffi table
---@param a launcher.native_call.type a gp-class argument type
---@param v any the Lua value to pass
---@param what string what to call this argument in an error message
---@return any word the 64-bit value for the argument's x register
local function gp_word(ffi, a, v, what)
    if a.ptr then
        if v == nil then return ffi.cast("uint64_t", 0) end
        local tv = type(v)
        if tv == "number" then
            if v % 1 ~= 0 then error(("%s: pointer from non-integer number"):format(what), 0) end
            return ffi.cast("uint64_t", ffi.cast("uintptr_t", v))
        elseif tv == "cdata" or tv == "string" then
            local ok, p = pcall(ffi.cast, "uintptr_t", v)
            if not ok then error(("%s: cannot take an address of this value"):format(what), 0) end
            return ffi.cast("uint64_t", p)
        else
            error(("%s: pointer argument must be nil, number, cdata or string"):format(what), 0)
        end
    end
    if a.bool then
        if type(v) == "cdata" then v = not u64_is_zero(ffi, v) end
        return ffi.cast("uint64_t", (v and v ~= 0) and 1 or 0)
    end
    local b = box_for(ffi, a.ctype)
    ---@return nil
    local ok, err = pcall(function() b.arr[0] = v end)
    if not ok then error(("%s: %s"):format(what, tostring(err)), 0) end
    -- AAPCS64: narrow integers are passed extended; extend to 64 bits so the
    -- callee sees a correct value whichever width it reads.
    local u = ffi.cast(a.signed and "int64_t" or "uint64_t",
                       ffi.cast(("%s*"):format(a.ctype), b.arr)[0])
    return ffi.cast("uint64_t", u)
end

---@param ffi table
---@param a launcher.native_call.type an fp-class argument type
---@param v any the Lua value to pass
---@param what string what to call this argument in an error message
---@return any word the 64-bit value for the argument's d register
local function fp_word(ffi, a, v, what)
    local b = box_for(ffi, a.ctype)
    ---@return nil
    local ok, err = pcall(function() b.arr[0] = v end)
    if not ok then error(("%s: %s"):format(what, tostring(err)), 0) end
    if a.size == 4 then
        -- A float argument occupies s_n, i.e. the low 32 bits of d_n.
        return ffi.cast("uint64_t", ffi.cast("uint32_t*", b.arr)[0])
    end
    return ffi.cast("uint64_t*", b.arr)[0]
end

---@param ffi table
---@param plan launcher.native_call.plan
---@param ... any exactly plan.n arguments
---@return table gp register index -> 64-bit word, for x0..x7
---@return table fp register index -> 64-bit word, for d0..d7
function M.marshal(ffi, plan, ...)
    local n = select("#", ...)
    if n ~= plan.n then
        error(("native call expects %d argument(s), got %d"):format(plan.n, n), 0)
    end
    local gp, fp = {}, {}
    for i = 1, plan.n do
        local a = plan.args[i]
        local v = select(i, ...)
        local what = ("argument #%d (%s)"):format(i, a.ctype)
        if a.class == "gp" then gp[a.reg] = gp_word(ffi, a, v, what)
        else fp[a.reg] = fp_word(ffi, a, v, what) end
    end
    return gp, fp
end

---@param ffi table
---@param ret launcher.native_call.type the plan's return type
---@param raw any the 64-bit word the capture gadget stored
---@return any value nil for void, boolean for bool, else number or cdata
function M.decode(ffi, ret, raw)
    local r = ret
    if r.class == "void" then return nil end
    if r.class == "fp" then
        if r.size == 4 then
            local b = box_for(ffi, "float")
            ffi.cast("uint32_t*", b.arr)[0] = ffi.cast("uint32_t", raw)
            return tonumber(b.arr[0])
        end
        local b = box_for(ffi, "double")
        ffi.cast("uint64_t*", b.arr)[0] = raw
        return tonumber(b.arr[0])
    end
    if r.bool then return not u64_is_zero(ffi, raw) end
    if r.ptr then return ffi.cast(r.ctype, ffi.cast("uintptr_t", raw)) end
    if r.size == 8 then
        return ffi.cast(r.signed and "int64_t" or "uint64_t", raw)
    end
    local cast = ("%s"):format(r.ctype)
    local v = ffi.cast(cast, ffi.cast(r.signed and "int64_t" or "uint64_t", raw))
    return tonumber(v)
end

-- ------------------------------------------------------------------- arena
local arena = nil
-- Per-image constants that used to be recomputed on every single call: the
-- capture gadget's instruction word (the image does not change) and the
-- result sentinel (a fixed 64-bit value whose construction costs several
-- casts). Both are keyed so a different image cannot pick up a stale value.
local cap_cache = {}

-- The one arena every call reuses: control block, chain stack, context
-- block, and the cached 64-bit views of all three.
---@param ffi table
---@return table arena ctrl, stack, ctx and their cached addresses and views
local function reserve(ffi)
    if not arena then
        arena = {
            ctrl  = jank_ffi.ctrl(ffi, 0x200),
            stack = ffi.new("uint8_t[?]", M.layout.STACK_SIZE),
            ctx   = ffi.new("uint8_t[?]", M.CTX.SIZE + 0x20),
        }
        ---@param buf any a cdata buffer
        ---@return number address the first 16-byte-aligned address inside buf
        local function align(buf)
            local raw = tonumber(ffi.cast("uintptr_t", buf))
            return raw + (0x10 - raw % 0x10) % 0x10
        end
        arena.ctx_addr = align(arena.ctx)
        -- Cached 64-bit views of the three arena buffers.
        --
        -- ffi.cast costs about 1.4 us on this VM - the DynASM FFI blocks
        -- are missing, so every cast takes the slow C path - while a store
        -- through an existing pointer costs about 0.2. construct() used to
        -- spend 143 us of a 183 us call doing roughly 120 casts. Casting
        -- once per buffer and indexing from then on removes essentially all
        -- of that, and changes nothing about what gets written.
        arena.ctx_w = ffi.cast("uint64_t *", ffi.cast("uintptr_t", arena.ctx_addr))
        arena.ctx_b = ffi.cast("uint8_t *", ffi.cast("uintptr_t", arena.ctx_addr))
        arena.stack_addr = tonumber(ffi.cast("uintptr_t", arena.stack))
        arena.stack_w = ffi.cast("uint64_t *",
                                 ffi.cast("uintptr_t", arena.stack_addr))
        arena.ctrl_w = ffi.cast("uint64_t *",
                                ffi.cast("uintptr_t", arena.ctrl.addr))
        -- Which prepared frame is currently installed, so a repeat call to
        -- the same target can skip rebuilding it.
        arena.installed = nil
    end
    return arena
end

-- Drop the arena, the readiness flag and the cached sentinel together: a
-- new image must rebuild all three.
---@return nil
function M.reset() arena = nil; M.ready = nil; sentinel_cached = nil end

-- Allocate the arena without calling anything. Offline tests use this so the
-- ctx template buffer exists before construct() copies from it.
---@param ffi table
---@return table arena
function M.prime(ffi) return reserve(ffi) end

---@param ffi table
---@param addr number absolute address
---@return any pointer uint64_t* at addr
local function p64(ffi, addr) return ffi.cast("uint64_t*", ffi.cast("uintptr_t", addr)) end

-- ---------------------------------------------------------------- preflight
---@param ffi table
---@param base number image base
---@param rva number offset from base
---@param expected string lowercase hex of the expected bytes
---@return boolean matched
local function check_bytes(ffi, base, rva, expected)
    local p = ffi.cast("const uint8_t*", ffi.cast("uintptr_t", base + rva))
    local got = {}
    for i = 0, #expected / 2 - 1 do got[#got + 1] = ("%02x"):format(tonumber(p[i])) end
    return table.concat(got) == expected
end

-- Every byte the chain will execute is checked before any transfer of
-- control, including the pieces this module inherited from the removed GP
-- bridge. An unfamiliar image fails closed here rather than mid-chain.
---@param ffi table
---@param info table resolved image: sdk_base and off
---@return boolean? ok nil when a gadget is missing or its bytes are wrong
---@return string? reason
function M.preflight(ffi, info)
    if not (info and info.sdk_base and info.off) then return nil, "unresolved SDK" end
    for _, key in ipairs(M.CHAIN) do
        local rva = info.off[key]
        if not rva then return nil, "missing SDK offset " .. key end
        local options = offsets.signature(key, info)
        if not options or #options == 0 then
            return nil, "no signature declared for " .. key
        end
        local matched = false
        for _, expected in ipairs(options) do
            if check_bytes(ffi, info.sdk_base, rva, expected) then matched = true; break end
        end
        if not matched then return nil, "wrong SDK bytes at " .. key end
    end
    return true
end

-- ------------------------------------------------------------------- ready
-- Validate the image once and allocate the arena. This replaces the old
-- mandatory snapshot: it keeps the byte checks that must happen before any
-- transfer of control, without needing a native call to get there.
---@param ffi table
---@param info table resolved image: sdk_base and off
---@return boolean? ok nil when preflight refused the image
---@return string? reason
function M.ensure_ready(ffi, info)
    if M.ready then return true end
    local ok, why = M.preflight(ffi, info)
    if not ok then return nil, why end
    reserve(ffi)                      -- ffi.new zero-fills, so ctx starts zero
    M.ready = true
    return true
end

-- ---------------------------------------------------------------- construct
-- The frames one call runs on, and the addresses a caller or a test needs to
-- check them. All of it lives in the arena, so the next call overwrites it.
---@class launcher.native_call.frames
---@field ctrl launcher.jank_ffi.ctrl the control block the thunk walks
---@field ctx number aligned address of the context block
---@field stack any uint8_t[] owning the chain's stack
---@field fake_frame number F, the fake fiber frame
---@field fake_sp number P, SP after the first fiber switch
---@field target_sp number S0, the SP the target is entered on
---@field unwind_sp number Q, the second pop_gp's staging area
---@field capture number absolute address of the capture gadget
---@field path "int"|"fp" which capture variant this frame set up

-- Builds every frame the chain consumes. Pure memory writes: no transfer of
-- control happens here, which is what makes the whole layout offline-testable.
---@param ffi table
---@param info table resolved image: sdk_base and off
---@param plan launcher.native_call.plan
---@param target any absolute address of the callee: a number, or pointer cdata
---@param gp table? marshalled x0..x7 words by register index
---@param fp table? marshalled d0..d7 words by register index
---@return launcher.native_call.frames frames
function M.construct(ffi, info, plan, target, gp, fp)
    gp, fp = gp or {}, fp or {}
    local sdk, off, L = info.sdk_base, info.off, M.layout
    -- Addresses are plain Lua numbers below 2^53 here, and assigning a
    -- number to a uint64_t slot converts it exactly. The casts this used to
    -- do cost about 1.4 us each on this VM, for no change in the bytes
    -- written, so a number is used directly and only a cdata target is
    -- converted.
    local target_word = target
    if type(target) ~= "number" then
        target_word = ffi.cast("uint64_t", ffi.cast("uintptr_t", target))
        assert(not u64_is_zero(ffi, target_word), "null native callee")
    else
        assert(target ~= 0, "null native callee")
    end
    local held = reserve(ffi)
    local ctrl, ctx = held.ctrl, held.ctx_addr
    local raw = held.stack_addr
    local P  = raw + 0x10000 + (16 - raw % 16) % 16   -- 64 KiB callee headroom
    local F  = P - L.FAKE_FRAME_SIZE                  -- fiber frame, SP=F on entry
    local S0 = P + 0x50                               -- target's SP (16-aligned)
    local Q  = S0 + L.CAPTURE_FRAME                   -- second pop_gp staging
    -- Writes go through the arena's cached 64-bit views: an index replaces
    -- a pair of casts. One helper per buffer, because the three buffers sit
    -- at unrelated addresses and inferring the target from the address
    -- would be a guess. Everything written below is 8-byte aligned by
    -- construction.
    local stack_w, ctx_w, ctrl_w = held.stack_w, held.ctx_w, held.ctrl_w
    ---@param addr number an address inside the chain stack
    ---@param v any the 64-bit word to store
    ---@return nil
    local function puts(addr, v) stack_w[(addr - raw) / 8] = v end
    ---@param addr number an address inside the context block
    ---@param v any the 64-bit word to store
    ---@return nil
    local function putc(addr, v) ctx_w[(addr - ctx) / 8] = v end
    ---@param addr number an address inside the control block
    ---@param v any the 64-bit word to store
    ---@return nil
    local function putb(addr, v) ctrl_w[(addr - ctrl.addr) / 8] = v end

    -- Zero the context, then write only the argument and control fields. See
    -- the note at the top: no register the callee can observe needs a live
    -- value, x18 included, and that was measured rather than assumed.
    ffi.fill(held.ctx_b, M.CTX.SIZE, 0)

    -- Arguments. Unused banks are zeroed so a stale value can never be read
    -- as an argument by a callee we mis-declared.
    for i = 0, 7 do
        putc(ctx + M.CTX.X(i), gp[i] or 0)
        putc(ctx + M.CTX.D(i), fp[i] or 0)
    end

    local cap_rva, x19
    if plan.ret.path == "fp" then
        cap_rva = off.fp_capture
        -- fp_capture: x8 -> [x8+0x30] = callee; d0 stored at [x19].
        putb(ctrl.addr + L.FP_SLOT + 0x30, target_word)
        putc(ctx + M.CTX.X(8), ctrl.addr + L.FP_SLOT)
        x19 = ctrl.addr + L.RESULT
    else
        cap_rva = off.fiber_capture
        -- fiber_capture: blr x22 (1.0.1f) or blr x21 (1.0.1o); x0 -> [x19+0x10].
        local cap_word = cap_cache[sdk + cap_rva]
        if not cap_word then
            cap_word = tonumber(ffi.cast("const uint32_t*",
                ffi.cast("uintptr_t", sdk + cap_rva))[0])
            cap_cache[sdk + cap_rva] = cap_word
        end
        if cap_word == 0xd63f02c0 then        -- blr x22
            putc(ctx + M.CTX.X(22), target_word)
        elseif cap_word == 0xd63f02a0 then    -- blr x21
            putc(ctx + M.CTX.X(21), target_word)
        else
            error(("unrecognised capture gadget: %08x"):format(cap_word))
        end
        putc(ctx + M.CTX.X(8), 0)
        x19 = ctrl.addr
    end
    putc(ctx + M.CTX.X(19), x19)
    putc(ctx + M.CTX.X(29), F)
    putc(ctx + M.CTX.SP, S0)
    putc(ctx + M.CTX.LR, sdk + cap_rva)

    -- Fake fiber frame: the first switch restores x19/x30 and SP=F+0xf0=P.
    puts(F + 0x08, ctrl.addr)                  -- x19, survives into pop_gp
    puts(F + 0x58, F)                          -- x29, diagnostics only
    puts(F + 0x60, sdk + off.fiber_pop_gp)     -- x30

    -- First pop_gp: x0 = &ctx, then ret into the context restore gadget.
    puts(P + 0x00, ctx)
    for i = 1, 7 do puts(P + i * 8, 0) end
    puts(P + 0x40, F)                          -- x29
    puts(P + 0x48, sdk + off.ctx_restore)      -- x30

    -- The capture gadget's pop window, read AFTER the target returns. Both
    -- variants use frame 0x30 and take x29/x30 from [S0]/[S0+8].
    puts(S0 + 0x00, F)                         -- x29
    puts(S0 + 0x08, sdk + off.fiber_pop_gp)    -- x30 -> second pop_gp
    puts(S0 + 0x10, 0)                         -- x22 (int) / x21 (fp)
    puts(S0 + 0x18, 0)                         -- x21 (int)
    puts(S0 + 0x20, 0)                         -- x20
    puts(S0 + 0x28, ctrl.addr)                 -- x19

    -- Second pop_gp: the two fiber slot pointers, in reverse order, then the
    -- switch that restores this same invocation's launder frame.
    puts(Q + 0x00, ctrl.addr + L.FAKE)
    puts(Q + 0x08, ctrl.addr + L.SAVED)
    for i = 2, 7 do puts(Q + i * 8, 0) end
    puts(Q + 0x40, F)
    puts(Q + 0x48, sdk + off.fiber_switch)

    -- Launder inputs: x1 from ctrl+0x38 (must be nonzero), callee from
    -- ctrl+0x48, x0 from ctrl+0x50, and a forced zero result count on return.
    ctrl_w[0] = ctrl.addr + 0x80
    ctrl_w[(0x80 + jank_ffi.VT_CALLEE) / 8] = sdk + off.launder
    ctrl_w[off.launder_arg1 / 8] = ctrl.addr + L.FAKE    -- must be nonzero
    ctrl_w[off.launder_callee / 8] = sdk + off.fiber_switch
    ctrl_w[off.launder_arg0 / 8] = ctrl.addr + L.SAVED
    ctrl_w[L.SAVED / 8] = 0                              -- first switch fills
    ctrl_w[L.FAKE / 8] = F                               -- first switch input
    ctrl_w[L.RESULT / 8] = sentinel(ffi)                 -- capture overwrites
    return { ctrl = ctrl, ctx = ctx, stack = held.stack, fake_frame = F,
             fake_sp = P, target_sp = S0, unwind_sp = Q,
             capture = sdk + cap_rva, path = plan.ret.path }
end

-- ------------------------------------------------------------------- invoke
-- One completed call: the decoded return plus the raw word it came from, so
-- a caller that wants the other view of x0 does not have to call again.
---@class launcher.native_call.result
---@field value any the decoded return, nil for a void call
---@field raw any the 64-bit word the capture gadget stored

---@param ffi table
---@param victim any the C victim object jank_ffi borrows a lua_State from
---@param info table resolved image: sdk_base and off
---@param plan launcher.native_call.plan
---@param target any absolute address of the callee
---@param ... any exactly plan.n arguments
---@return launcher.native_call.result? result nil when the chain did not complete
---@return string? reason
function M.invoke(ffi, victim, info, plan, target, ...)
    if not M.ready then
        local ok, why = M.ensure_ready(ffi, info)
        if not ok then return nil, why end
    end
    local gp, fp = M.marshal(ffi, plan, ...)
    local setup = M.construct(ffi, info, plan, target, gp, fp)
    local result, err = jank_ffi.call_ptr(ffi, victim,
                                      info.sdk_base + info.off.thunk_ptr,
                                      setup.ctrl)
    if not result then return nil, err end
    if result.ret ~= 0 then return nil, "BC_FUNCC returned a nonzero result count" end
    local L = M.layout
    -- Addresses are below 2^53, so tonumber() compares them exactly; the
    -- cdata == cdata that would read more naturally is defect 2 above.
    if u64_is_zero(ffi, setup.ctrl.u64(L.SAVED)[0]) or
       tonumber(setup.ctrl.u64(L.FAKE)[0]) == setup.fake_frame then
        return nil, "fiber switches did not complete"
    end
    local raw = setup.ctrl.u64(L.RESULT)[0]
    if u64_eq(ffi, raw, sentinel(ffi)) and plan.ret.class ~= "void" then
        -- The capture store is unconditional, so an untouched sentinel means
        -- the target was never entered.
        return nil, "capture gadget did not store a result"
    end
    return { value = M.decode(ffi, plan.ret, raw), raw = raw }
end

-- -------------------------------------------------------- callable surface
-- A PLAIN LUA CLOSURE, deliberately not an ffi.metatype __call.
--
-- The original design made declare() return a struct cdata with a metatype
-- __call, because lj_cf_ffi_meta___call tailcalls the ctype metamethod
-- (main+0x46238..0x46278) instead of reaching the dead dispatch stub. That
-- code path is present, but on this build ANY Lua metamethod installed
-- through ffi.metatype is fatal: measured on console, a metatype whose
-- __tostring is a Lua function kills the process on the first tostring(),
-- and likewise a Lua __call on the first invocation - with a trivial
-- `return 42` body that makes no native call at all, so the chain in this
-- module was not involved. Breadcrumbs: launcher_log.txt '[ffitest] STEP D' and
-- '[mmprobe] -> tostring' are the last lines before each crash. This is the
-- same family of defect as the broken 64-bit cdata equality above: this
-- port's cdata metamethod dispatch cannot be relied on.
--
-- A closure needs none of it. It is the ordinary VM call path the launcher
-- already uses everywhere, it takes varargs, and it cannot be reached by any
-- ffi metamethod machinery.

local described = setmetatable({}, { __mode = "k" })

-- ------------------------------------------------- safe metatype wrapper
-- ROOT CAUSE (proven in Ghidra, lane luajit-vm): this VM was generated by
-- buildvm with the DynASM `FFI` conditional OFF while the C library has
-- LJ_HASFFI=1, so every `.if FFI` block is missing from the interpreter while
-- the C code calling it is present. ->cont_dispatch (main+0x55a64) lost both
-- of its guards, so it reaches `br x0` with the continuation value that
-- lj_meta_tailcall installs (LJ_CONT_TAILCALL == 0) and branches to address
-- 0. Every C-function-to-Lua metamethod tailcall is therefore instant death:
-- cdata __call, a function __index/__newindex, __tostring, __pairs, and all
-- cdata arithmetic/comparison metamethods.
--
-- What survives, verified on console: a metatype whose __index is a TABLE,
-- because ffi_index_meta only tailcalls when the metamethod is a function and
-- resolves a table through lj_meta_tget in C. Methods work that way too
-- (the lookup returns the function, and calling it is an ordinary Lua call).
--
-- So this wrapper allows exactly that shape and turns every fatal one into a
-- Lua error, which is the difference between a stack trace and a reboot.
M.FATAL_METAMETHODS = {
    __call = "cdata __call tailcalls into Lua (ffi_meta___call)",
    __tostring = "cdata __tostring tailcalls into Lua (ffi_meta___tostring)",
    __pairs = "cdata __pairs tailcalls into Lua (ffi_pairs)",
    __ipairs = "cdata __ipairs tailcalls into Lua (ffi_pairs)",
    __eq = "cdata comparison metamethods tailcall into Lua (lj_carith_meta)",
    __lt = "cdata comparison metamethods tailcall into Lua (lj_carith_meta)",
    __le = "cdata comparison metamethods tailcall into Lua (lj_carith_meta)",
    __len = "cdata __len tailcalls into Lua (lj_carith_meta)",
    __concat = "cdata __concat tailcalls into Lua (lj_carith_meta)",
    __add = "cdata arithmetic metamethods tailcall into Lua (lj_carith_meta)",
    __sub = "cdata arithmetic metamethods tailcall into Lua (lj_carith_meta)",
    __mul = "cdata arithmetic metamethods tailcall into Lua (lj_carith_meta)",
    __div = "cdata arithmetic metamethods tailcall into Lua (lj_carith_meta)",
    __mod = "cdata arithmetic metamethods tailcall into Lua (lj_carith_meta)",
    __pow = "cdata arithmetic metamethods tailcall into Lua (lj_carith_meta)",
    __unm = "cdata arithmetic metamethods tailcall into Lua (lj_carith_meta)",
}

-- metatype(ffi, "ctype", { __index = <table>, __gc = <C-free only> })
---@param ffi table
---@param ctype string the cdecl to attach the metatable to
---@param mt table metamethods; every tailcalling shape is refused
---@return any ctype the metatype constructor ffi.metatype returned
function M.metatype(ffi, ctype, mt)
    assert(type(mt) == "table", "metatype table expected")
    for k, v in pairs(mt) do
        local why = M.FATAL_METAMETHODS[k]
        if why then
            error(("%s is fatal on this LuaJIT build: %s, and ->cont_dispatch "
                   .. "has no FFI guard, so it branches to address 0. Use a "
                   .. "table __index (methods work) or a plain closure.")
                  :format(k, why), 2)
        end
        if k == "__index" or k == "__newindex" then
            if type(v) ~= "table" then
                error(("%s must be a TABLE on this LuaJIT build: a function "
                       .. "metamethod reaches lj_meta_tailcall and kills the "
                       .. "process. Put methods in a table instead."):format(k), 2)
            end
        end
    end
    return ffi.metatype(ctype, mt)
end

-- declare(ffi, victim, info, "double", {"double","double"}, addr) -> function
---@param ffi table
---@param victim any the C victim object jank_ffi borrows a lua_State from
---@param info table resolved image: sdk_base and off
---@param ret string return ctype, or "void"
---@param args string[] argument ctypes, in order
---@param address any absolute address of the callee: a number, or pointer cdata
---@return fun(...): any fn a plain Lua closure, NOT callable cdata
---@return launcher.native_call.plan plan the compiled signature
function M.declare(ffi, victim, info, ret, args, address)
    local plan = M.compile({ ret = ret, args = args })
    local addr = ffi.cast("uint64_t", ffi.cast("uintptr_t", address))
    assert(not u64_is_zero(ffi, addr), "null native callee")
    local target = tonumber(ffi.cast("uintptr_t", address))
    ---@param ... any exactly plan.n arguments
    ---@return any value the decoded return; a failed call raises instead
    local fn = function(...)
        local res, err = M.invoke(ffi, victim, info, plan, target, ...)
        if not res then error("native call failed: " .. tostring(err), 2) end
        return res.value
    end
    described[fn] = { addr = target, plan = plan, ret = ret, args = args }
    return fn, plan
end

-- What a declared callable points at, for logs and diagnostics.
---@param fn function a callable M.declare returned
---@return string? description nil when fn was not declared here
---@return table? detail addr, plan, ret and args
function M.describe(fn)
    local d = described[fn]
    if not d then return nil end
    return ("native<0x%x>(%s)->%s"):format(d.addr,
           table.concat(d.args, ","), d.ret), d
end

M._described = described

-- ----------------------------------------------- the socket dispatch form
-- launcher/socket.lua takes its native dispatch as an argument and defaults to
-- this. It is the contract the removed GP bridge used to provide:
--
--     dispatch(ffi, victim, info, target, args) -> { raw, int32, int64 }
--                                               -> nil, why
--
-- Arguments are declared as pointers, which accept integers, pointer cdata,
-- strings and nil alike, so an fd, a size and a buffer address all pass
-- through unchanged. The result table is { raw, int32, int64 }, the shape
-- launcher/socket.lua reads.
--
-- This is also why consolidating was worth it: the old GP bridge re-ran its
-- full byte preflight on EVERY call, costing 0.300 ms and 0.060 KB of
-- garbage per call on console against 0.178 ms and 0.028 KB here (3000-call
-- interleaved runs, same target). The socket stack polls every frame.
--
-- M.gp_invoke is that dispatch, and this alias is its shape. The other two
-- modules that take one as an argument - launcher/socket.lua and
-- launcher/native.lua - should reference this name rather than respell it.
---@alias launcher.native_call.dispatch fun(ffi: table, victim: any, info: table, target: number, args: table): launcher.native_call.dispatch_result?, string?

-- The raw x0 a dispatch returns, plus the two narrower views of it, so a
-- caller does not have to cast (which costs about 1.4 us here) to read it.
---@class launcher.native_call.dispatch_result
---@field raw any the 64-bit word the capture gadget stored
---@field int32 any raw as int32_t cdata
---@field int64 any raw as int64_t cdata

local gp_plans = {}

-- Exposed so tests can exercise the real marshaller against the plan this
-- builds. The first version of gp_invoke passed args[1]..args[8]
-- unconditionally, which makes select("#") see eight arguments and fails
-- every call with "expects 3 argument(s), got 8" -- and the unit test missed
-- it because it stubbed M.invoke, the very function that checks arity. Real
-- nn::socket calls on hardware caught it immediately.
---@param n integer how many pointer-sized arguments the plan carries
---@return launcher.native_call.plan? plan nil when more than 8 were asked for
---@return string? reason
function M.gp_plan(n)
    local plan = gp_plans[n]
    if not plan then
        local spec = {}
        for i = 1, n do spec[i] = "void *" end
        local ok, built = pcall(M.compile, { ret = "uint64_t", args = spec })
        if not ok then return nil, tostring(built) end
        plan = built
        gp_plans[n] = plan
    end
    return plan
end

-- The launcher.native_call.dispatch above, spelled out.
---@param ffi table
---@param victim any the C victim object jank_ffi borrows a lua_State from
---@param info table resolved image: sdk_base and off
---@param target number absolute address of the callee
---@param args table? up to eight integer/pointer arguments
---@return launcher.native_call.dispatch_result? result nil when the call failed
---@return string? reason
function M.gp_invoke(ffi, victim, info, target, args)
    args = args or {}
    local n = #args
    local plan, why = M.gp_plan(n)
    if not plan then return nil, why end
    -- exactly n arguments, never a padded eight
    local res, err = M.invoke(ffi, victim, info, plan, target, unpack(args, 1, n))
    if not res then return nil, err end
    local raw = res.raw
    return { raw = raw,
             int32 = ffi.cast("int32_t", raw),
             int64 = ffi.cast("int64_t", raw) }
end

return M
