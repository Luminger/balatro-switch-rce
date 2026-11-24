-- The SDK's filesystem mount table, read directly out of the image.
--
-- nn::fs keeps its mounts as a linked list whose nodes sit 8 bytes after
-- their FileSystemAccessor: the name is 16 bytes at accessor+24 and the
-- implementation pointer is at accessor+40. Walking it costs nothing but
-- aligned reads - no native call, no service session, no handle - so this
-- answers "is our save actually mounted, under what name, and what else is
-- mounted" in any state that can read memory at all, including one where
-- the native-call bridge has not come up.
--
-- Every pointer is bounds-checked before it is followed and every visited
-- node is remembered, because a wrong head offset or a torn list would
-- otherwise walk off the end of the mapping - which is exactly the
-- unsoundness the old backward page scan for MOD0 was removed for.
local M = {}

M.OFFSET_KEYS = { "save_mount_head" }

-- Enough for any plausible mount set; a list longer than this is a sign the
-- walk is following something that is not the mount table.
M.TABLE_LIMIT = 32
local NAME_AT, NAME_SIZE, IMPLEMENTATION_AT = 24, 16, 40

---@class launcher.mounts.entry
---@field name string            mount name, e.g. "save"
---@field node integer           list node address
---@field accessor integer       FileSystemAccessor address
---@field implementation integer implementation pointer at accessor+40

---@param info table? resolved image
---@return boolean available
---@return string? reason
function M.available(info)
    for _, key in ipairs(M.OFFSET_KEYS) do
        if not (info and info.off and info.off[key]) then
            return false, ("this image declares no %s offset"):format(key)
        end
    end
    return true
end

-- The console's user address space is 39 bits wide, and an accessor is
-- 8-aligned. Host tests allocate their fake tables on the heap, so the
-- bound is injectable exactly as save_commit.lua has always had it.
---@param address any
---@return boolean
function M.plausible(address)
    return type(address) == "number" and address > 0x10000
        and address < 2 ^ 39 and address % 8 == 0
end

-- Walk the table.
--
-- is_valid(address) is injectable for host tests; the default is the
-- console's own bound.
---@param ffi table
---@param info table resolved image, for sdk_base and the head offset
---@param is_valid? fun(address: any): boolean
---@return launcher.mounts.entry[]? entries
---@return string? reason
function M.list(ffi, info, is_valid)
    local ok, why = M.available(info)
    if not ok then return nil, why end
    if type(ffi) ~= "table" or type(info.sdk_base) ~= "number"
       or info.sdk_base <= 0 then
        return nil, "no sdk image"
    end
    is_valid = is_valid or M.plausible

    -- A 64-bit read. tonumber on a uint64_t cdata can in principle decline,
    -- and every caller here feeds the result to a bounds check, so an
    -- unreadable word becomes 0 - which no bound accepts - rather than a
    -- nil that would compare as an error.
    ---@param address integer
    ---@return integer
    local function u64(address)
        return tonumber(ffi.cast("uint64_t*", ffi.cast("uintptr_t", address))[0]) or 0
    end

    local head = info.sdk_base + info.off.save_mount_head
    if not is_valid(head) then return nil, "invalid mount table head" end

    local entries, seen = {}, {}
    local node = u64(head + 8)
    for _ = 1, M.TABLE_LIMIT do
        if node == head then return entries end       -- list closed cleanly
        if not is_valid(node) or seen[node] then
            return nil, "invalid or cyclic mount table"
        end
        seen[node] = true
        local accessor = node - 8
        local name = ffi.string(ffi.cast("const char*",
            ffi.cast("uintptr_t", accessor + NAME_AT)), NAME_SIZE)
        local stop = name:find("\0", 1, true)
        if stop then name = name:sub(1, stop - 1) end
        entries[#entries + 1] = {
            name = name, node = node, accessor = accessor,
            implementation = u64(accessor + IMPLEMENTATION_AT),
        }
        node = u64(node + 8)
    end
    return nil, ("mount table longer than %d entries"):format(M.TABLE_LIMIT)
end

-- The accessor for one mount name, or nil plus why. `save` is the
-- launcher's own save; the game's other mounts are read-only romfs views.
---@param ffi table
---@param info table
---@param name string
---@param is_valid? fun(address: any): boolean
---@return launcher.mounts.entry? entry
---@return string? reason
function M.find(ffi, info, name, is_valid)
    local entries, why = M.list(ffi, info, is_valid)
    if not entries then return nil, why end
    for _, entry in ipairs(entries) do
        if entry.name == name then return entry end
    end
    return nil, ("no %q mount in table"):format(name)
end

-- One line per mount, for an operator reading it over RPC.
---@param entries launcher.mounts.entry[]
---@return string
function M.describe(entries)
    local out = {}
    for _, entry in ipairs(entries) do
        out[#out + 1] = ("%-16s accessor 0x%x  implementation 0x%x")
            :format(entry.name, entry.accessor, entry.implementation)
    end
    if #out == 0 then out[1] = "no mounts in table" end
    return table.concat(out, "\n")
end

return M
