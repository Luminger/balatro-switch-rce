-- Reading a save filesystem over fsp-srv: open a directory, read its
-- entries, walk the tree.
--
-- This is what lets the launcher say what is INSIDE another account's save
-- rather than only how large it is. The listing it produces is the same
-- shape launcher.savedata.classify takes, so a foreign save and the
-- running title's own save are judged by one piece of logic.
--
-- TWO DESCRIPTOR KINDS, AND THE DIFFERENCE MATTERS. The path argument
-- travels as a POINTER buffer, which the kernel copies into the server's
-- own pointer buffer before the handler runs: fs never sees our memory for
-- it. The directory entries come back through a MAP-ALIAS buffer, which is
-- our memory for the duration of the request - so that path keeps the
-- receive guards launcher.service brackets every reply with, and a server
-- that writes past the size we declared loses its reply.
local savedata = require("launcher.savedata")

local M = {}

-- IFileSystem
M.OPEN_DIRECTORY = 9
-- IDirectory
M.READ = 0
M.GET_ENTRY_COUNT = 1

-- Open modes for OpenDirectory.
M.DIRECTORIES, M.FILES, M.ALL = 1, 2, 3

-- DirectoryEntry: name[0x301], pad[3], type(s8), pad[3], size(s64).
M.ENTRY_SIZE = 0x310
local NAME_SIZE = 0x301
local TYPE_AT, SIZE_AT = 0x305, 0x309      -- 1-based offsets into an entry
local TYPE_DIRECTORY = 0

-- A save is shallow and small; these bound a walk that is reading a
-- structure another process owns.
M.MAX_DEPTH, M.MAX_ENTRIES = 6, 4096
-- Entries per Read request. Each is 0x310 bytes, so this is the receive
-- buffer size the session must be able to carry.
M.BATCH = 16

---@class launcher.filesystem.entry
---@field name string
---@field directory boolean
---@field size integer

---@param bytes string one DirectoryEntry
---@return launcher.filesystem.entry
local function decode_entry(bytes)
    local name = bytes:sub(1, NAME_SIZE)
    local stop = name:find("\0", 1, true)
    if stop then name = name:sub(1, stop - 1) end
    local size = 0
    for i = 8, 1, -1 do size = size * 256 + bytes:byte(SIZE_AT + i - 1) end
    return {name = name, directory = bytes:byte(TYPE_AT) == TYPE_DIRECTORY,
            size = size}
end

-- Open a directory on an IFileSystem. Returns an owned IDirectory handle.
---@param session table
---@param filesystem integer IFileSystem handle
---@param path string absolute path inside the save, e.g. "/"
---@param mode integer? one of M.DIRECTORIES, M.FILES, M.ALL
---@return integer? directory
---@return string? reason
function M.open_directory(session, filesystem, path, mode)
    mode = mode or M.ALL
    -- u32 open mode, padded to the 8 bytes the raw argument area uses.
    local input = string.char(mode, 0, 0, 0, 0, 0, 0, 0)
    local reply, why = session.call_path(filesystem, M.OPEN_DIRECTORY, path, input)
    if not reply then return nil, "open directory uncertain: " .. tostring(why) end
    if reply.result ~= 0 then
        if #reply.moves > 0 then
            return nil, "a refused OpenDirectory still returned a handle"
        end
        return nil, ("open %q refused: %s"):format(path, tostring(reply.result))
    end
    if #reply.moves ~= 1 then
        return nil, ("OpenDirectory returned %d handles"):format(#reply.moves)
    end
    return reply.moves[1]
end

-- Read one batch of entries. An empty table means the directory is
-- exhausted, which is how the caller knows to stop.
---@param session table
---@param directory integer IDirectory handle
---@param batch integer? entries per request
---@return launcher.filesystem.entry[]? entries
---@return string? reason
function M.read_entries(session, directory, batch)
    batch = batch or M.BATCH
    local want = batch * M.ENTRY_SIZE
    local reply, why = session.call(directory, M.READ, "", {recv_size = want})
    if not reply then return nil, "directory read uncertain: " .. tostring(why) end
    if reply.result ~= 0 then
        return nil, ("directory read refused: %s"):format(tostring(reply.result))
    end
    if #reply.out < 8 then return nil, "directory read returned no count" end
    local count = 0
    for i = 8, 1, -1 do count = count * 256 + reply.out:byte(i) end
    if count > batch then
        -- The server claiming more entries than the buffer could hold means
        -- the reply does not describe what is in our memory.
        return nil, ("directory read claims %d entries for %d slots")
            :format(count, batch)
    end
    local entries = {}
    for index = 1, count do
        local at = (index - 1) * M.ENTRY_SIZE + 1
        entries[index] = decode_entry(reply.recv:sub(at, at + M.ENTRY_SIZE - 1))
    end
    return entries
end

-- Walk a save filesystem into a listing classify() understands.
--
-- Paths come back relative to the root with no leading slash, matching what
-- love.filesystem produces for the running title's own save, so one
-- classifier serves both.
---@param session table
---@param filesystem integer IFileSystem handle
---@return launcher.savedata.entry[]? entries
---@return string? reason
---@return boolean? truncated
function M.walk(session, filesystem)
    local entries = {}
    local truncated = false

    ---@param prefix string
    ---@param depth integer
    ---@return string? reason
    local function descend(prefix, depth)
        if depth > M.MAX_DEPTH then return nil end
        local path = prefix == "" and "/" or ("/" .. prefix)
        local directory, why = M.open_directory(session, filesystem, path)
        if not directory then return why end

        local children = {}
        while true do
            local batch, read_why = M.read_entries(session, directory)
            if not batch then
                session.close(directory)
                return read_why
            end
            if #batch == 0 then break end
            for _, entry in ipairs(batch) do
                if #entries >= M.MAX_ENTRIES then
                    truncated = true
                    break
                end
                local relative = prefix == "" and entry.name
                    or (prefix .. "/" .. entry.name)
                entries[#entries + 1] = {path = relative, size = entry.size,
                                         directory = entry.directory}
                if entry.directory then children[#children + 1] = relative end
            end
            if truncated then break end
        end

        local closed, close_why = session.close(directory)
        if not closed then return close_why end
        for _, child in ipairs(children) do
            local child_why = descend(child, depth + 1)
            if child_why then return child_why end
        end
        return nil
    end

    local why = descend("", 1)
    if why then return nil, why end
    return entries, nil, truncated
end

-- Walk a save and classify what it holds, in one call.
---@param session table
---@param filesystem integer
---@param identity string? the title's save identity directory
---@return launcher.savedata.verdict? verdict
---@return string? reason
function M.inspect(session, filesystem, identity)
    local entries, why, truncated = M.walk(session, filesystem)
    if not entries then return nil, why end
    local verdict = savedata.classify(entries, identity)
    verdict.truncated = truncated or false
    return verdict
end

return M
