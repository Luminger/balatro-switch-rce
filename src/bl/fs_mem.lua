-- fs_mem.lua — memory primitives over the launcher's LuaJIT ffi.
-- Port of the CivSwitchFS loader API surface (read8/16/32/64, write8/16/32/64,
-- allocPage, writeStr, readHexBytes) that src/core/* consumed from
-- globalThis.__CIVSWITCH_CORE_API__ (CivSwitchFS src/core/memory.js, transport.js).
--
-- LuaJIT-defect discipline (bl/ffi_call.lua:111-128): no <n>ULL literals, no
-- cdata==, no cdata metamethods. Addresses are plain Lua numbers (exact to
-- 2^53; every address we touch is < 2^39). 64-bit VALUES are moved as
-- {hi,lo} pairs or split inline; nothing we store in a u64 exceeds 2^53
-- except tick deltas, which we also keep < 2^53 by differencing.
local ffi = require("ffi")

local M = { registry = {}, n_allocs = 0 }

local U32 = 4294967296.0

local function p8(a)  return ffi.cast("uint8_t*",  ffi.cast("uintptr_t", a)) end
local function p16(a) return ffi.cast("uint16_t*", ffi.cast("uintptr_t", a)) end
local function p32(a) return ffi.cast("uint32_t*", ffi.cast("uintptr_t", a)) end
local function p64(a) return ffi.cast("uint64_t*", ffi.cast("uintptr_t", a)) end
M.p8, M.p16, M.p32, M.p64 = p8, p16, p32, p64

function M.rd8(a)  return tonumber(p8(a)[0]) end
function M.rd16(a) return tonumber(p16(a)[0]) end
function M.rd32(a) return tonumber(p32(a)[0]) end

-- u64 as exact Lua number when < 2^53 (addresses, sizes, small counters).
function M.rd64n(a)
    local lo = tonumber(p32(a)[0])
    local hi = tonumber(p32(a + 4)[0])
    return hi * U32 + lo, hi, lo
end

-- u64 as {hi, lo} (exact for any value).
function M.rd64(a)
    return tonumber(p32(a + 4)[0]), tonumber(p32(a)[0])
end

function M.wr8(a, v)  p8(a)[0]  = ffi.cast("uint8_t", v) end
function M.wr16(a, v) p16(a)[0] = ffi.cast("uint16_t", v) end
function M.wr32(a, v) p32(a)[0] = ffi.cast("uint32_t", v) end

function M.wr64parts(a, hi, lo)
    p32(a)[0] = ffi.cast("uint32_t", lo)
    p32(a + 4)[0] = ffi.cast("uint32_t", hi)
end

-- v must be a non-negative integer < 2^53.
function M.wr64(a, v)
    v = math.floor(v)
    local hi = math.floor(v / U32)
    local lo = v - hi * U32
    M.wr64parts(a, hi, lo)
end

function M.u64eq(a_hi, a_lo, b_hi, b_lo)
    return a_hi == b_hi and a_lo == b_lo
end

-- Allocate a keep-forever buffer, page-aligned at the start, with `bytes` of
-- usable space. Returns the aligned address. (CivSwitch allocPage,
-- memory.js:45-48 — page alignment is required by the kernel for the IPC
-- buffers we place in X/A/B descriptors.)
function M.allocPage(bytes)
    local raw = ffi.new("uint8_t[?]", bytes + 0x2000)
    M.n_allocs = M.n_allocs + 1
    local addr = tonumber(ffi.cast("uintptr_t", raw))
    local aligned = addr + (0x1000 - addr % 0x1000) % 0x1000
    M.registry[#M.registry + 1] = raw   -- strong ref: GC must never reclaim
    M.registry[aligned] = raw
    return aligned
end

-- Fill/copy on the main thread. ffi.fill / ffi.copy are plain C library
-- entry points (the launcher itself uses ffi.fill at bl/ffi_call.lua:489),
-- not metamethod dispatch — safe on this build.
function M.fill(dst, c, n) ffi.fill(p8(dst), n, c) end
function M.copy(dst, src, n) ffi.copy(p8(dst), ffi.cast("const uint8_t*", ffi.cast("uintptr_t", src)), n) end

-- writeStr (memory.js:51-55).
function M.writeStr(buf, s)
    for i = 1, #s do M.wr8(buf + i - 1, s:byte(i)) end
    M.wr8(buf + #s, 0)
end

-- readHexBytes (util.mjs:334-339).
function M.readHexBytes(addr, count)
    local out = {}
    for i = 0, count - 1 do
        out[#out + 1] = ("%02x"):format(M.rd8(addr + i))
    end
    return table.concat(out)
end

-- Byte-array helpers over a native buffer (AnalysisBytes analog for buffers).
function M.bufReadU32(a)
    return M.rd32(a)
end
function M.bufReadU64n(a) return M.rd64n(a) end
function M.bufReadU64(a) return M.rd64(a) end

function M.wr64big(a, hilo)
    M.wr64parts(a, hilo[1], hilo[2])
end

-- Compare n bytes at two addresses, word-wise (util.mjs buffersEqualFast:404-426).
function M.buffersEqual(a, b, n)
    local off = 0
    while off + 8 <= n do
        if M.rd32(a + off) ~= M.rd32(b + off) or M.rd32(a + off + 4) ~= M.rd32(b + off + 4) then
            return false
        end
        off = off + 8
    end
    while off < n do
        if M.rd8(a + off) ~= M.rd8(b + off) then return false end
        off = off + 1
    end
    return true
end

-- hasByteDifferentFast (util.mjs:434-448), poison-fill checks.
function M.hasByteDifferent(addr, n, v)
    local rep32 = (v * 0x01010101) % 4294967296
    local off = 0
    while off + 8 <= n do
        if M.rd32(addr + off) ~= rep32 or M.rd32(addr + off + 4) ~= rep32 then
            return true
        end
        off = off + 8
    end
    while off < n do
        if M.rd8(addr + off) ~= v then return true end
        off = off + 1
    end
    return false
end

function M.hex32(v) return ("0x%08x"):format(v % 4294967296) end

return M
