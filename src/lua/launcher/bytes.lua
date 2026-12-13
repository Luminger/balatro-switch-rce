-- Byte and hex primitives, in one place.
--
-- These were written five times over: every module that gates image code
-- against a declared signature had its own "read n bytes and format them as
-- hex", each deriving the length slightly differently (#want, #expected/2,
-- an explicit count). They are one-liners, which is exactly why five copies
-- is worse than one - a length computed differently in one of them is a
-- gate that passes on bytes it never compared.
--
-- NOT a general utility box. The hot native-call path deliberately keeps
-- its own cached casts: ffi.cast costs about 1.4 us on this VM, the
-- per-call preflight has a measured budget, and routing those through a
-- shared function would add an indirection to the one path that counts
-- casts. Everything cold uses this.
local M = {}

---@param str string
---@return string hex lowercase, two characters per byte
function M.hex(str)
    return (str:gsub(".", function(b) return ("%02x"):format(b:byte()) end))
end

---@param hex string
---@return string bytes
function M.unhex(hex)
    assert(#hex % 2 == 0, "odd hex string")
    return (hex:gsub("..", function(pair) return string.char(tonumber(pair, 16)) end))
end

-- Read `count` bytes of memory and return them as hex, for comparison
-- against a signature. The caller is responsible for the address being
-- mapped; every caller in the launcher derives it from a resolved profile.
---@param ffi table
---@param address integer
---@param count integer
---@return string hex
function M.read_hex(ffi, address, count)
    return M.hex(ffi.string(ffi.cast("const char*",
        ffi.cast("uintptr_t", address)), count))
end

-- A little-endian 64-bit integer as bytes, so callers never hand-roll it.
---@param value integer
---@return string bytes
function M.u64(value)
    local out = {}
    for _ = 1, 8 do
        out[#out + 1] = string.char(value % 256)
        value = math.floor(value / 256)
    end
    return table.concat(out)
end

-- A little-endian 64-bit integer read out of a string at a 0-based offset.
---@param str string
---@param offset integer 0-based
---@return integer
function M.rd64(str, offset)
    local total = 0
    for i = 8, 1, -1 do total = total * 256 + str:byte(offset + i) end
    return total
end

-- A 32-bit field, read as 32 bits.
--
-- Not rd64 masked down. rd64 accumulates into a double, so bytes above the
-- field decide the low bits of the result and the mask returns a confident
-- wrong number rather than the field: with 0xffffffff sitting four bytes
-- above a refcount, the refcount reads as something it is not. Narrow
-- fields are read narrowly.
---@param str string
---@param offset integer 0-based offset of the first byte
---@return integer value
function M.rd32(str, offset)
    local a, b, c, d = str:byte(offset + 1, offset + 4)
    assert(a and b and c and d, "four bytes needed for a 32-bit field")
    return a + b * 256 + c * 65536 + d * 16777216
end

---@param value integer
---@return string
function M.address(value)
    return ("0x%x"):format(value)
end

return M
