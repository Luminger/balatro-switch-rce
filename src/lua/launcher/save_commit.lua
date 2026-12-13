-- Profiled save-data committer for durable stage records.
--
-- The SDK keeps its mount table at a profile-specific location, reached
-- either directly or through an image global (Arco uses the latter). The
-- linked-list nodes sit 8 bytes after their FileSystemAccessor; name is at
-- accessor+24 and implementation at +40. The launcher's own save is mounted
-- under "save". Walking the table is pure memory reads, so it can run in any
-- state that can read memory.
--
-- Committing that save is FileSystemAccessor::Commit(this) at sdk+0xa3e30
-- (lock at this+0x50, tail-dispatch through this->[+0x28] vtable+0x78 -
-- the same accessor layout the mount walker reads). It takes one pointer
-- argument and returns the fsp-srv Result in x0. Profile selection happens
-- once in resolve.lua; Find and Commit come from its selected SDK offsets.
local mounts = require("launcher.mounts")

local M = {}

-- Addresses come from the selected image's offsets (save_find,
-- save_commit, save_mount_head). Missing offsets mean no committer.
-- save_mount_head belongs to launcher.mounts, which does the walk.
M.OFFSET_KEYS = { "save_find", "save_commit" }

-- Find the launcher's own "save" mount accessor. Returns accessor or
-- nil+why; never raises (callers treat an unavailable committer as
-- non-fatal). The mount-address bound is injectable for host tests.
---@param ffi table
---@param info launcher.resolve.image? resolved image: sdk_base plus off
---@param is_valid? fun(address: any): boolean
---@return integer? accessor FileSystemAccessor address
---@return string? reason
function M.find_save_accessor(ffi, info, is_valid)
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
    -- fake images at ordinary heap addresses, so the bound is injectable.
    ---@param a any candidate address
    ---@return boolean
    is_valid = is_valid or function(a)
        return type(a) == "number" and a > 0x10000 and a < 2 ^ 39 and a % 8 == 0
    end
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
