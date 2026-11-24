-- What is in a save, and what kind of save it is.
--
-- This lives in the launcher rather than in a payload because every caller
-- that wants to say anything about a save needs it: the per-account survey,
-- a pre-flight check before staging, an operator asking what a slot holds.
-- A payload only formats what this returns.
--
-- TWO SHAPES OF LISTING. From inside the running title, love.filesystem is
-- already rooted INSIDE the save identity directory (save:/.lovegame), so
-- `conf.lua` sits at the root of what we can see. A save opened from the
-- outside - another account's, over fsp-srv - is rooted one level up, where
-- the identity directory itself is an entry. classify() handles both: give
-- it the identity name and it reports which shape it saw.
--
-- EACH SAVE GETS TWO INDEPENDENT FLAGS: whether it carries the game's own
-- save, and whether it carries the exploit. A save can hold both, and
-- neither flag speaks to completeness - a half-copied launcher is an
-- exploited save, and an exploited save is reported as such whether or not
-- it would boot. Sizes are split the same way, so the two can be told
-- apart by weight as well as by presence.
-- One entry of a save listing, relative to the listing root.
---@class launcher.savedata.entry
---@field path string
---@field size integer?
---@field directory boolean?

-- What a save holds. The two flags are independent and neither speaks to
-- completeness.
---@class launcher.savedata.verdict
---@field rooted_inside boolean   listing was already inside the identity dir
---@field exploit boolean         carries launcher files
---@field game_save boolean       carries files that are not ours
---@field ran boolean             the launcher has written its log here
---@field bytes integer
---@field files integer
---@field directories integer
---@field exploit_bytes integer
---@field game_bytes integer
---@field entry_points string[]
---@field launcher_files integer
---@field game_files string[]
---@field runtime_files string[]
---@field truncated boolean?
---@field identity string? the save-identity directory the flags are scoped to
---@field outside_files integer files beside the identity directory
---@field outside_bytes integer bytes beside the identity directory
---@field outside string[] a few of their paths, for a report
---@field build_id string?
---@field tracked_files integer?
---@field tracked_bytes integer?

local M = {}

-- The shadows that make the title load us instead of the game, and the
-- directory holding everything they require.
M.ENTRY_POINTS = { "conf.lua", "main.lua" }
M.LAUNCHER_DIR = "launcher"
-- Artefacts the launcher writes into the save. Present in a save that has
-- RUN the launcher, absent in one that was merely installed, and never part
-- of the identity.
M.RUNTIME_FILES = { "launcher_log.txt", "launcher_phase.txt",
                    "launcher_diag.txt", "launcher_stage.txt" }

local MAX_DEPTH, MAX_ENTRIES = 6, 4096

---@param list string[]
---@param name string
---@return boolean
local function contains(list, name)
    for _, candidate in ipairs(list) do
        if candidate == name then return true end
    end
    return false
end

-- Describe a listing: an array of {path=, size=, directory=} relative to
-- the listing root. Pure, so the fsp-srv path can feed it a foreign save's
-- listing and get the same answer as the local one.
--
--   identity : the save identity directory name for the title, when the
--              listing may be rooted outside it (nil when already inside).
---@param entries launcher.savedata.entry[]
---@param identity string? identity directory name, when the listing may be rooted above it
---@return launcher.savedata.verdict
function M.classify(entries, identity)
    local out = {
        rooted_inside = true,
        -- flags
        exploit = false, game_save = false, ran = false,
        -- sizes
        bytes = 0, files = 0, directories = 0,
        exploit_bytes = 0, game_bytes = 0,
        -- the detail behind the flags
        entry_points = {}, launcher_files = 0, game_files = {},
        runtime_files = {},
        -- Content beside the identity directory rather than inside it. The
        -- flags above describe the identity directory only, so a save can
        -- hold megabytes that none of them mention; an operator deciding
        -- whether a slot is safe to overwrite needs to be told.
        outside_files = 0, outside_bytes = 0, outside = {},
        identity = identity,
    }
    local prefix = ""
    if identity then
        for _, e in ipairs(entries) do
            if e.path == identity and e.directory then
                out.rooted_inside = false
                prefix = identity .. "/"
                break
            end
        end
    end

    local launcher_prefix = M.LAUNCHER_DIR .. "/"
    for _, e in ipairs(entries) do
        local path = e.path
        local skip = false
        if prefix ~= "" then
            if path:sub(1, #prefix) ~= prefix then
                skip = true
                if path ~= identity then
                    out.outside_files = out.outside_files + 1
                    out.outside_bytes = out.outside_bytes + (e.size or 0)
                    if #out.outside < 8 then
                        out.outside[#out.outside + 1] = path
                    end
                end
            else
                path = path:sub(#prefix + 1)
                if path == "" then skip = true end
            end
        end
        if not skip then
            local size = e.size or 0
            local ours = false
            if e.directory then
                out.directories = out.directories + 1
                if path == M.LAUNCHER_DIR then
                    out.exploit, ours = true, true
                end
            else
                out.files = out.files + 1
                out.bytes = out.bytes + size
                if contains(M.ENTRY_POINTS, path) then
                    out.entry_points[#out.entry_points + 1] = path
                    out.exploit, ours = true, true
                elseif path:sub(1, #launcher_prefix) == launcher_prefix then
                    out.launcher_files = out.launcher_files + 1
                    out.exploit, ours = true, true
                elseif contains(M.RUNTIME_FILES, path) then
                    out.runtime_files[#out.runtime_files + 1] = path
                    out.ran, ours = true, true
                else
                    out.game_files[#out.game_files + 1] = path
                    out.game_save = true
                end
                if ours then out.exploit_bytes = out.exploit_bytes + size
                else out.game_bytes = out.game_bytes + size end
            end
        end
    end
    return out
end

-- List the running title's OWN save. Only the save is listed: the real
-- love.filesystem merges savedata with the romfs game source, so an
-- unfiltered walk would report the game's own modules as save contents.
-- getRealDirectory is what separates them, and is required rather than
-- worked around: without it the answer would be wrong, not approximate.
---@return launcher.savedata.entry[]? entries nil when savedata cannot be told from romfs
---@return string? reason
---@return boolean? truncated
function M.list_own()
    local fs = love and love.filesystem
    if not fs then return nil, "no love.filesystem" end
    if not (fs.getSaveDirectory and fs.getRealDirectory) then
        return nil, "this LOVE build cannot tell savedata from romfs"
    end
    local save_root = fs.getSaveDirectory()
    if type(save_root) ~= "string" or save_root == "" then
        return nil, "no save directory"
    end

    local entries, truncated = {}, false
    ---@param dir string
    ---@param depth integer
    ---@return nil
    local function walk(dir, depth)
        if depth > MAX_DEPTH or truncated then return end
        local ok, items = pcall(fs.getDirectoryItems, dir)
        if not (ok and type(items) == "table") then return end
        for _, name in ipairs(items) do
            local path = dir == "" and name or (dir .. "/" .. name)
            if #entries >= MAX_ENTRIES then truncated = true; return end
            local from = fs.getRealDirectory(path)
            if from == save_root then
                local info = fs.getInfo(path)
                local directory = info and info.type == "directory"
                entries[#entries + 1] = {path = path, size = info and info.size,
                                         directory = directory}
                if directory then walk(path, depth + 1) end
            end
        end
    end
    walk("", 1)
    return entries, nil, truncated
end

-- The running title's own save, classified, with the build identity of the
-- launcher actually installed in it.
---@return launcher.savedata.verdict? verdict
---@return string? reason
function M.own()
    local entries, why, truncated = M.list_own()
    if not entries then return nil, why end
    local verdict = M.classify(entries)
    verdict.truncated = truncated or false
    local ok, fingerprint = pcall(require, "launcher.fingerprint")
    if ok then
        local id, count, bytes = fingerprint.compute()
        verdict.build_id, verdict.tracked_files, verdict.tracked_bytes =
            id, count, bytes
    end
    return verdict
end

-- One line per fact, for an operator reading it over RPC or in the log.
---@param verdict launcher.savedata.verdict
---@return string
function M.describe(verdict)
    local out = {
        ("exploit=%s game_save=%s%s"):format(
            tostring(verdict.exploit), tostring(verdict.game_save),
            verdict.ran and " (has run)" or ""),
        ("%d files, %d directories, %d bytes (exploit %d, game %d)")
            :format(verdict.files, verdict.directories, verdict.bytes,
                    verdict.exploit_bytes, verdict.game_bytes),
    }
    if verdict.build_id then
        out[#out + 1] = ("installed launcher %s (%d tracked files, %dB)")
            :format(verdict.build_id, verdict.tracked_files or 0,
                    verdict.tracked_bytes or 0)
    end
    if #verdict.entry_points > 0 then
        out[#out + 1] = "shadows: " .. table.concat(verdict.entry_points, ", ")
    end
    -- Reported unconditionally: a save with no game files inside the
    -- identity directory can still hold megabytes beside it, and the flags
    -- above describe only what is inside.
    if verdict.outside_files > 0 then
        out[#out + 1] = ("%d file(s), %d bytes beside %s, which the flags above do not cover: %s")
            :format(verdict.outside_files, verdict.outside_bytes,
                    tostring(verdict.identity or "the identity directory"),
                    table.concat(verdict.outside, ", "))
    end
    if #verdict.game_files > 0 then
        out[#out + 1] = ("%d game file(s): %s"):format(#verdict.game_files,
            table.concat(verdict.game_files, ", "))
    end
    if verdict.truncated then
        out[#out + 1] = ("listing truncated at %d entries"):format(MAX_ENTRIES)
    end
    return table.concat(out, "\n")
end

return M
