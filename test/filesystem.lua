-- Reading a save filesystem over fsp-srv.
--
-- Entries arrive through a map-alias buffer, which is our memory filled in
-- by another process, so the tests build real DirectoryEntry bytes and
-- check both the decode and what happens when the server's reply does not
-- describe what is in that memory.
---@param T table test runner
---@param H table harness
---@return nil
return function(T, H)
    local check = T.check
    local filesystem = require("launcher.filesystem")
    local savedata = require("launcher.savedata")

    ---@param name string
    ---@param directory boolean
    ---@param size integer
    ---@return string bytes one DirectoryEntry
    local function entry(name, directory, size)
        local out = name .. string.rep("\0", 0x301 - #name)
        out = out .. string.rep("\0", 3)                     -- pad
        out = out .. string.char(directory and 0 or 1)        -- type
        out = out .. string.rep("\0", 3)                      -- pad
        local le = {}
        local value = size
        for _ = 1, 8 do le[#le + 1] = string.char(value % 256); value = math.floor(value / 256) end
        out = out .. table.concat(le)
        assert(#out == filesystem.ENTRY_SIZE, "entry must be 0x310 bytes")
        return out
    end

    ---@param count integer
    ---@return string
    local function s64(count)
        local out, value = {}, count
        for _ = 1, 8 do out[#out + 1] = string.char(value % 256); value = math.floor(value / 256) end
        return table.concat(out)
    end

    -- A scripted session whose directories are declared as a path -> entries
    -- table, handing out one handle per open and one batch per read.
    ---@param tree table<string, string[]>
    ---@return table
    local function scripted(tree)
        local s = {closed = {}, opened = {}, reads = {}, next_handle = 50}
        local state = {}
        s.call_path = function(handle, command, path, input)
            if command == filesystem.OPEN_DIRECTORY then
                local listing = tree[path]
                if not listing then
                    return {result = 0x7d202, out = "", moves = {}, copies = {}}
                end
                s.next_handle = s.next_handle + 1
                state[s.next_handle] = {listing = listing, at = 1, path = path}
                s.opened[#s.opened + 1] = path
                return {result = 0, out = "", moves = {s.next_handle}, copies = {}}
            end
            return {result = 0, out = "", moves = {}, copies = {}}
        end
        ---@param handle integer
        ---@param command integer
        ---@param input string?
        ---@param opts table
        ---@return table reply
        s.call = function(handle, command, input, opts)
            local directory = state[handle]
            if command ~= filesystem.READ or not directory then
                return {result = 0xdead, out = "", moves = {}, copies = {}}
            end
            s.reads[#s.reads + 1] = {handle = handle, recv_size = opts.recv_size}
            local slots = math.floor((opts.recv_size or 0) / filesystem.ENTRY_SIZE)
            local payload, count = {}, 0
            while directory.at <= #directory.listing and count < slots do
                payload[#payload + 1] = directory.listing[directory.at]
                directory.at = directory.at + 1
                count = count + 1
            end
            local recv = table.concat(payload)
            recv = recv .. string.rep("\0", (opts.recv_size or 0) - #recv)
            if s.lie_count then count = s.lie_count end
            return {result = 0, out = s64(count), recv = recv,
                    moves = {}, copies = {}}
        end
        ---@param handle integer
        ---@return boolean
        s.close = function(handle)
            s.closed[#s.closed + 1] = handle
            state[handle] = nil
            return true
        end
        return s
    end

    -- --------------------------------------------------------- one level
    local flat = scripted{["/"] = {entry("conf.lua", false, 1515),
                                   entry("main.lua", false, 4078)}}
    local handle = assert(filesystem.open_directory(flat, 7, "/"))
    check("opening the root yields an owned directory handle", handle == 51)
    local batch = assert(filesystem.read_entries(flat, handle))
    check("entries decode name, type and size",
          #batch == 2 and batch[1].name == "conf.lua"
          and batch[1].directory == false and batch[1].size == 1515
          and batch[2].size == 4078)
    check("the read asks for a whole number of entry slots",
          flat.reads[1].recv_size == filesystem.BATCH * filesystem.ENTRY_SIZE)
    local exhausted = assert(filesystem.read_entries(flat, handle))
    check("an exhausted directory reads empty, which ends the loop",
          #exhausted == 0)

    -- -------------------------------------------------------- a whole walk
    local tree = scripted{
        ["/"] = {entry("conf.lua", false, 1515), entry("main.lua", false, 4078),
                 entry("launcher", true, 0), entry("settings.jkr", false, 900)},
        ["/launcher"] = {entry("app.lua", false, 20000),
                         entry("assets", true, 0)},
        ["/launcher/assets"] = {entry("mono.ttf", false, 9260)},
    }
    local entries = assert(filesystem.walk(tree, 7))
    local byname = {}
    for _, e in ipairs(entries) do byname[e.path] = e end
    check("the walk descends into subdirectories", #entries == 7
          and byname["launcher/app.lua"] ~= nil
          and byname["launcher/assets/mono.ttf"] ~= nil)
    check("paths are relative to the root, as the local walk produces",
          byname["conf.lua"] ~= nil and byname["/conf.lua"] == nil)
    check("directories are flagged and files carry their size",
          byname["launcher"].directory == true
          and byname["launcher/assets/mono.ttf"].size == 9260)
    check("every directory opened is closed again",
          #tree.closed == 3 and #tree.opened == 3)

    -- The listing feeds the same classifier the running title's save uses.
    local verdict = assert(filesystem.inspect(tree, 7))
    check("a foreign save classifies with the shared logic",
          verdict.exploit == true and verdict.game_save == true
          and verdict.game_files[1] == "settings.jkr")

    -- ------------------------------------------------- malformed replies
    -- A server claiming more entries than the buffer could hold is not
    -- describing our memory, so the reply must be refused.
    local liar = scripted{["/"] = {entry("a.lua", false, 1)}}
    liar.lie_count = filesystem.BATCH + 5
    local lied, lied_why = filesystem.read_entries(liar,
        assert(filesystem.open_directory(liar, 7, "/")))
    check("a count larger than the buffer is refused",
          lied == nil and tostring(lied_why):find("claims", 1, true))

    -- A directory that cannot be opened stops the walk with a reason
    -- rather than reporting a partial listing as complete.
    local broken = scripted{["/"] = {entry("locked", true, 0)}}
    local partial, partial_why = filesystem.walk(broken, 7)
    check("a subdirectory that will not open fails the walk",
          partial == nil and tostring(partial_why):find("refused", 1, true))

    -- An empty save is a valid answer.
    local empty = scripted{["/"] = {}}
    local none = assert(filesystem.walk(empty, 7))
    check("an empty save walks to an empty listing", #none == 0)
    check("and classifies as carrying neither",
          savedata.classify(none).exploit == false
          and savedata.classify(none).game_save == false)
end
