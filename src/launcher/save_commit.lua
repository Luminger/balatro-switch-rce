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
local mounts = require("launcher.mounts")
local offsets = require("launcher.offsets")

local M = {}

-- Addresses come from the running image's profile (save_find, save_commit,
-- save_mount_head) and the accepted bytes from the signature library, both
-- in offsets.lua. An image that declares none has no committer.
-- save_mount_head belongs to launcher.mounts, which does the walk.
M.OFFSET_KEYS = { "save_find", "save_commit" }

-- Find the launcher's own "save" mount accessor. Returns accessor or
-- nil+why; never raises (callers treat an unavailable committer as
-- non-fatal). byte_gate(key) is injectable for tests.
---@param ffi table
---@param info launcher.resolve.image? resolved image: sdk_base plus off
---@param byte_gate? fun(key: string): boolean, string? one offset key's gate
---@param is_valid? fun(address: any): boolean
---@return integer? accessor FileSystemAccessor address
---@return string? reason
function M.find_save_accessor(ffi, info, byte_gate, is_valid)
    local sdk = type(info) == "table" and info.sdk_base or nil
    local off = type(info) == "table" and info.off or nil
    if type(ffi) ~= "table" or type(sdk) ~= "number" or sdk <= 0 then
        return nil, "no sdk image"
    end
    -- Past the guard, info is the resolved image the two readers below are
    -- handed; the sdk_base check above is what proves it.
    ---@cast info launcher.resolve.image
    for _, key in ipairs(M.OFFSET_KEYS) do
        if not (off and off[key]) then
            return nil, ("this image declares no %s offset"):format(key)
        end
    end
    -- The Switch's user space is 39 bits wide; host-side tests allocate
    -- their fake images at ordinary heap addresses, so the bound check
    -- is injectable like the byte gate.
    ---@param a any candidate address
    ---@return boolean
    is_valid = is_valid or function(a)
        return type(a) == "number" and a > 0x10000 and a < 2 ^ 39 and a % 8 == 0
    end
    -- byte_gate(key) is injectable for tests; the default asks the
    -- registry, which owns both the offsets and the accepted encodings.
    ---@param key string
    ---@return boolean ok
    ---@return string? reason
    byte_gate = byte_gate or function(key)
        return offsets.verify(ffi, info, key)
    end
    local ok, why = byte_gate("save_find")
    if not ok then return nil, why end
    ok, why = byte_gate("save_commit")
    if not ok then return nil, why end

    -- The traversal itself lives in launcher.mounts: it is the same walk
    -- an operator uses to list mounts, and two copies of a pointer-chasing
    -- loop is one too many.
    local entry, mount_why = mounts.find(ffi, info, "save", is_valid)
    if not entry then return nil, mount_why end
    if not is_valid(entry.implementation) then
        return nil, "save accessor has no implementation"
    end
    return entry.accessor
end

return M
