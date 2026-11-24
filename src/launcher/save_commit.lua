-- Byte-gated save-data committer for durable stage records.
--
-- The SDK keeps its mount table at sdk+0xb35870 (verified by fs-race's
-- mount census: a linked list whose nodes sit 8 bytes after their
-- FileSystemAccessor; name at accessor+24, implementation at +40). The
-- launcher's own save is mounted under the name "save". Walking the table
-- is pure memory reads - no native call, no bridge - so it can run in any
-- state that can read memory.
--
-- Committing that save is FileSystemAccessor::Commit(this) at sdk+0xa3e30
-- (lock at this+0x50, tail-dispatch through this->[+0x28] vtable+0x78 -
-- the same accessor layout fs-race byte-gates). It takes one pointer
-- argument and returns the fsp-srv Result in x0.
--
-- Both offsets are pinned to the exact 1.0.1o SDK image with byte gates:
-- the Find signature at sdk+0xaaf10 proves the image build (the same gate
-- fs-race's mount census uses), the Commit prologue proves the function.
local offsets = require("launcher.offsets")

local M = {}

-- Addresses come from the running image's profile (save_find, save_commit,
-- save_mount_head) and the accepted bytes from the signature library, both
-- in offsets.lua. An image that declares none has no committer.
M.OFFSET_KEYS = { "save_find", "save_commit", "save_mount_head" }
M.TABLE_LIMIT = 32

local function hex_of(ffi, address, n)
    local p = ffi.cast("const uint8_t*", ffi.cast("uintptr_t", address))
    local out = {}
    for i = 0, n - 1 do out[#out + 1] = ("%02x"):format(tonumber(p[i])) end
    return table.concat(out)
end

-- Find the launcher's own "save" mount accessor. Returns accessor or
-- nil+why; never raises (callers treat an unavailable committer as
-- non-fatal). byte_gate(offset, hex) is injectable for tests; the default
-- reads live image bytes.
function M.find_save_accessor(ffi, info, byte_gate, is_valid)
    local sdk = type(info) == "table" and info.sdk_base or nil
    local off = type(info) == "table" and info.off or nil
    if type(ffi) ~= "table" or type(sdk) ~= "number" or sdk <= 0 then
        return nil, "no sdk image"
    end
    for _, key in ipairs(M.OFFSET_KEYS) do
        if not (off and off[key]) then
            return nil, ("this image declares no %s offset"):format(key)
        end
    end
    -- The Switch's user space is 39 bits wide; host-side tests allocate
    -- their fake images at ordinary heap addresses, so the bound check
    -- is injectable like the byte gate.
    is_valid = is_valid or function(a)
        return type(a) == "number" and a > 0x10000 and a < 2 ^ 39 and a % 8 == 0
    end
    byte_gate = byte_gate or function(offset, hex)
        local want = hex:gsub("..", function(h) return string.char(tonumber(h, 16)) end)
        local got = ffi.string(ffi.cast("const char*",
            ffi.cast("uintptr_t", sdk + offset)), #want)
        if got ~= want then return nil, ("image signature mismatch at +%x"):format(offset) end
        return true
    end
    local ok, why = byte_gate(off.save_find, offsets.signature("save_find", info)[1])
    if not ok then return nil, why end
    ok, why = byte_gate(off.save_commit, offsets.signature("save_commit", info)[1])
    if not ok then return nil, why end

    local function u64(a)
        return tonumber(ffi.cast("uint64_t*", ffi.cast("uintptr_t", a))[0])
    end
    local head = sdk + off.save_mount_head
    if not is_valid(head) then return nil, "invalid table head" end
    local node, seen = u64(head + 8), {}
    for _ = 1, M.TABLE_LIMIT do
        if node == head then break end
        if not is_valid(node) or seen[node] then
            return nil, "invalid or cyclic mount table"
        end
        seen[node] = true
        local accessor = node - 8
        local bytes = ffi.string(ffi.cast("const char*",
            ffi.cast("uintptr_t", accessor + 24)), 16)
        local name = bytes:match("^[^%z]*")
        if name == "save" then
            if not is_valid(u64(accessor + 40)) then
                return nil, "save accessor has no implementation"
            end
            return accessor
        end
        node = u64(node + 8)
    end
    return nil, "no save mount in table"
end

return M
