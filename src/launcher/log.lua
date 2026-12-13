-- Event log: bounded on-screen history, append-only savedata file, and an
-- abort-surviving phase breadcrumb. Build identity comes from the Lua files
-- actually installed, not git, a manual version or a boot counter.
--
-- The on-screen history and the build identity are read by other modules
-- (the console renders `lines`, the attest path reads `manifest`), so they
-- carry a contract rather than being inferred from empty initialisers.
---@class launcher.log
---@field lines string[] stamped lines, oldest first, at most `max` of them
---@field max integer
---@field manifest table[] per-file entries from launcher.fingerprint
---@field build_id string image identity, or a word saying why there is none
---@field generation integer bumped per rendered line; the frame cache key
local M = { lines = {}, max = 160, manifest = {}, build_id = "identifying",
            CREDIT = "Free and open source, download at: "..
                     "https://github.com/luminger/love2d-switch-rce" }

local LOG_FILE, PHASE_FILE = "launcher_log.txt", "launcher_phase.txt"

-- Every event is stamped on arrival with a millisecond wall clock.
--
-- os.date alone has one-second resolution, so the sub-second part comes from
-- the monotonic frame timer, anchored to os.time() once. Intervals between
-- entries are therefore exact, and the displayed time cannot run backwards
-- the way two independently sampled clocks can. The anchor is taken from an
-- integer os.time(), so the sub-second PHASE can be off by up to a second
-- against true civil time; the milliseconds are for ordering and durations,
-- not for correlating with another machine's clock.
---@type number?, number?
local anchor_wall, anchor_mono = nil, nil
---@type (fun(): number)?
local supplied_clock = nil

-- A worker without love.timer must install its own verified monotonic clock.
-- Reset this state's anchor when the clock changes; an os.clock anchor from
-- before the worker was ready is not in the native timer's epoch.
---@param clock (fun(): number)? nil restores the state's default clock
---@return boolean installed
function M.set_clock(clock)
    assert(clock == nil or type(clock) == "function", "a clock is a function")
    supplied_clock = clock
    anchor_wall, anchor_mono = nil, nil
    return supplied_clock ~= nil
end

---@return number seconds a clock that only moves forward
local function monotonic()
    if supplied_clock then return supplied_clock() end
    if love and love.timer and love.timer.getTime then return love.timer.getTime() end
    return os.clock()
end

---@return string stamp "HH:MM:SS.mmm", or "--:--:--.mmm" if os.date refused
function M.timestamp()
    local mono = monotonic()
    if not anchor_wall then anchor_wall, anchor_mono = os.time(), mono end
    local wall = anchor_wall + (mono - anchor_mono)
    local whole = math.floor(wall)
    local ms = math.floor((wall - whole) * 1000)
    local ok, clock = pcall(os.date, "%H:%M:%S", whole)
    return ("%s.%03d"):format(ok and clock or "--:--:--", ms)
end

-- The filesystem this module writes through.
--
-- Normally love.filesystem directly. Once a second thread can also write,
-- app.lua installs a launcher.locked_filesystem wrapper instead: two concurrent writers
-- crash this port's PhysFS, measured, so every writer must hold the same
-- lock. Until that moment there IS no second writer, which is why log.lua
-- works unwrapped from the first line of boot - long before the native
-- bridge the lock needs even exists.
---@type table?
local backend = nil

---@param fs table? love.filesystem, a launcher.locked_filesystem wrapper, or nil to unwrap
---@return boolean installed false when the backend was cleared
function M.set_filesystem(fs)
    backend = fs
    return backend ~= nil
end

-- Open shape on purpose: the wrapper is not love.filesystem, it only offers
-- the same methods, and before boot there is neither.
---@return table? fs
local function filesystem()
    return backend or (love and love.filesystem)
end

-- Writing the log to the save is an fsp-srv request that perturbs the
-- title's own heap, which matters for anything doing heap-sensitive work.
-- It is ON by default - crash forensics are worth a write - but a caller
-- can turn every save write (log, phase and stage) off for a run. The
-- screen and the console channel are unaffected; this gates the save only.
local file_logging = true

---@param enabled boolean? false turns every save write off; default on
---@return boolean on whether save writes are now enabled
function M.set_file_logging(enabled)
    file_logging = enabled ~= false
    return file_logging
end

---@return boolean on whether save writes are enabled
function M.file_logging() return file_logging end

---@param msg string an already stamped line
---@return nil
local function append_file(msg)
    if not file_logging then return end
    local fs = filesystem()
    if fs and fs.append then pcall(fs.append, LOG_FILE, tostring(msg) .. "\n") end
end

---@param name string
---@return string name unchanged, so a caller can pass it through
function M.phase(name)
    if file_logging then
        local fs = filesystem()
        if fs and fs.write then pcall(fs.write, PHASE_FILE, tostring(name)) end
    end
    return name
end

-- Durable stage records: an append-only history in launcher_stage.txt, COMMITTED
-- to the save immediately through an injected native committer, so a
-- wedge or hard crash cannot lose the last completed stage. launcher_phase.txt
-- keeps its current-phase overwrite semantics; stages are a trail, not a
-- state. The committer is installed by app.lua once the bridge resolves
-- (log.lua itself stays native-free and works before the bridge exists);
-- until then stages append without a commit, like every ordinary write.
local STAGE_FILE = "launcher_stage.txt"
---@type nil|fun(): boolean?, string?
local committer = nil

---@param fn? fun(): boolean?, string? true once the save is committed; anything else uninstalls
---@return boolean installed
function M.set_committer(fn)
    committer = type(fn) == "function" and fn or nil
    return committer ~= nil
end

---@param name any stringified into the stage trail
---@param detail? any appended to the record when it is not nil
---@return string? name nil when an installed committer did not confirm
---@return any reason why the commit did not happen, in that case
function M.stage(name, detail)
    name = tostring(name)
    local line = ("%s  STAGE %s %s"):format(M.timestamp(), name,
        detail ~= nil and tostring(detail) or "")
    -- A state that does not own the console does not write the save's files
    -- either: one writer, and it is the state that draws. The stage is still
    -- SAID, so it stays visible, but it is not claimed to be durable - there
    -- is no committer in that state to confirm it.
    -- No save writes when a state cannot own the console OR when save
    -- logging is off: the stage is still SAID, so it stays on the screen,
    -- but nothing durable is claimed and nothing touches the title heap.
    if not M.owns_console or not file_logging then
        M.info("SYS", "STAGE " .. name .. " " ..
               (detail ~= nil and tostring(detail) or ""))
        return name
    end
    local fs = filesystem()
    if fs and fs.append then pcall(fs.append, STAGE_FILE, line .. "\n") end
    if committer then
        local ok, committed, why = pcall(committer)
        if ok and committed == true then
            return name
        end
        -- A failed commit is recorded, never fatal: the launcher keeps
        -- serving and the stage trail names the durability gap.
        -- The committer's own words when it gave any, otherwise whatever it
        -- returned in their place. Kept in its own name rather than written
        -- back over the reason: the two are different types, and reusing one
        -- variable for both made the record's type a lie about what a caller
        -- gets back.
        local reason = why ~= nil and why or committed
        if fs and fs.append then
            pcall(fs.append, STAGE_FILE,
                ("%s  STAGE-COMMIT-FAILED %s %s\n")
                    :format(M.timestamp(), name, tostring(reason)))
        end
        return nil, reason
    end
    return name
end

-- Lines are stored already stamped, so the screen, the savedata file and an
-- RPC reader all see identical text; nothing re-derives a time later.
-- Bumped by every rendered line; the console's frame cache rebuilds when
-- it changes, so a new log event forces exactly one repaint.
M.generation = 0

-- THE CONSOLE SINK: how a line written anywhere reaches the screen.
--
-- Only one state owns the console. A line logged in any other one - a worker
-- VM, a native thread - lands in that state's own copy of M.lines, which
-- nothing draws. So the severity methods route it here, and main drains it each
-- frame. There is no separate call for it and no kind of line that is
-- treated differently: every line logged from anywhere reaches both the
-- state's own record and the screen.
M.SINK = "launcher_console"

-- Does THIS state draw the console? Main says so once, at boot. Anywhere
-- else the answer is no, which is what makes the routing automatic rather
-- than something each caller has to remember.
M.owns_console = false

---@return nil
function M.claim_console() M.owns_console = true end

-- Drain whatever any state has pushed, onto the console. Called from main's
-- tick, so it is BOUNDED: a thread that publishes faster than the screen
-- draws must not be able to hold the frame.
---@param budget integer? lines to take this call; 32 by default
---@return integer drained
function M.drain_sink(budget)
    local thread = rawget(_G, "love") and love.thread
    if not (thread and thread.getChannel) then return 0 end
    local channel = thread.getChannel(M.SINK)
    local drained = 0
    for _ = 1, (budget or 32) do
        local line = channel:pop()
        if line == nil then break end
        -- Recorded as it arrived. It was stamped where it was written, and
        -- re-stamping it here would date every line by when the screen got
        -- round to it instead of when it happened.
        M.lines[#M.lines + 1] = tostring(line)
        M.generation = M.generation + 1
        drained = drained + 1
    end
    return drained
end

-- Facility names WHAT spoke; the one letter names its severity. Neither
-- can be smuggled into an untyped prose prefix, and there is no generic
-- public log() whose caller can omit the level.
local LEVELS = {I=true, W=true, E=true, S=true}

-- What the console DRAWS, a plain display filter. nil means "all": by
-- default every line is shown. A set restricts the viewport to those
-- levels and/or facilities; the ring and the save are untouched, so a
-- filtered-out line is still recorded and still served over RPC - it is
-- only not spent a screen row. This is a reader's lens, not a log level.
---@type table<string, boolean>?
local show_levels = nil
---@type table<string, boolean>?
local show_facilities = nil

---@param list string[]? allowed values, or nil for all
---@return table<string, boolean>? set
local function to_set(list)
    if list == nil then return nil end
    local set = {}
    for _, v in ipairs(list) do set[v] = true end
    return set
end

-- Restrict what the console draws. `opts.levels` is a list of I/W/E/S and
-- `opts.facilities` a list of facility names; either omitted means "all of
-- that axis". Called with nothing, it clears the filter and shows
-- everything again. It never drops a line from the record.
---@param opts table? {levels?: string[], facilities?: string[]}
---@return nil
function M.set_display(opts)
    opts = opts or {}
    for _, level in ipairs(opts.levels or {}) do
        assert(LEVELS[level], "unknown display level: " .. tostring(level))
    end
    for _, facility in ipairs(opts.facilities or {}) do
        assert(M.FACILITIES[facility], "unknown display facility: " .. tostring(facility))
    end
    show_levels = to_set(opts.levels)
    show_facilities = to_set(opts.facilities)
end

-- Should a stamped line be drawn under the current filter? A line that does
-- not carry the "L [FAC]" shape (there is none in this launcher) is shown,
-- so a filter never hides something it could not classify.
---@param line string a stamped log line
---@return boolean
function M.displayed(line)
    if not (show_levels or show_facilities) then return true end
    local level, facility = line:match("^%S+%s+(%u)%s+%[(%u+)%]")
    if not level then return true end
    if show_levels and not show_levels[level] then return false end
    if show_facilities and not show_facilities[facility] then return false end
    return true
end
-- A facility is the source, never a severity or a worker suffix. New
-- subsystems join this list deliberately; an accidental tag is refused.
M.FACILITIES = {APP=true, GAME=true, NET=true, RPC=true, FTP=true,
                SYS=true, HASH=true, PROBE=true, FS=true, OPERATOR=true}
---@param level string one of I/W/E/S
---@param facility string uppercase subsystem name
---@param msg any stringified; each line becomes a separate event
---@return string text the original stringified message
local function emit(level, facility, msg)
    assert(LEVELS[level], "unknown log level")
    assert(M.FACILITIES[facility] == true, "unknown log facility: " ..
           tostring(facility))
    msg = tostring(msg)
    local stamp = M.timestamp()
    for line in (msg .. "\n"):gmatch("(.-)\n") do
        local stamped = ("%s  %s [%s] %s"):format(stamp,level,facility,line)
        -- A state that does not draw HANDS THE LINE OVER and keeps nothing:
        -- no local copy that nothing reads, and above all NO FILE WRITE.
        -- Appending to the log file means a filesystem request, and the
        -- states that log from a worker are the ones doing timing-sensitive
        -- filesystem work - so writing a line there would both perturb what
        -- is being measured and queue behind the very requests it is
        -- reporting on.
        local handed_over = false
        if not M.owns_console then
            local thread = rawget(_G, "love") and love.thread
            if thread and thread.getChannel then
                ---@return nil
                handed_over = pcall(function()
                    thread.getChannel(M.SINK):push(stamped)
                end)
            end
        end
        if not handed_over then
            M.lines[#M.lines + 1] = stamped
            append_file(stamped)
        end
        M.generation = M.generation + 1
    end
    while #M.lines > M.max do table.remove(M.lines, 1) end
    return msg
end

---@param facility string
---@param msg any
---@return string
function M.info(facility,msg) return emit("I",facility,msg) end
---@param facility string
---@param msg any
---@return string
function M.warn(facility,msg) return emit("W",facility,msg) end
---@param facility string
---@param msg any
---@return string
function M.error(facility,msg) return emit("E",facility,msg) end
---@param facility string
---@param msg any
---@return string
function M.success(facility,msg) return emit("S",facility,msg) end

-- Call f, logging a raise instead of propagating it.
--
-- The return type is whatever f returns, so callers that need a shape use
-- ---@cast at the call site rather than being promised one here.
---@param what any label for the error line
---@param f function
---@param ... any arguments for f
---@return any result f's first result, true if that was nil, nil if f raised
function M.try(what, f, ...)
    local ok, a = pcall(f, ...)
    if not ok then
        M.error("APP", ("%s: %s"):format(tostring(what), tostring(a)))
        return nil
    end
    return a == nil and true or a
end

---@return string id image fingerprint, or "nostamp"/"stampfail"
---@return integer files
---@return integer bytes
---@return table? manifest per-file entries, nil when no fingerprint was taken
---@return table? fingerprint the launcher.fingerprint module, when it loaded
local function build_id()
    local ok, stamp = pcall(require, "launcher.fingerprint")
    if not ok then return "nostamp", 0, 0, nil, nil end
    local ok2, id, n, bytes, manifest = pcall(stamp.compute)
    if not ok2 then return "stampfail", 0, 0, nil, nil end
    return id, n, bytes, manifest, stamp
end
M.build = build_id

-- Log the per-file manifest. Called where it earns its lines: when the
-- image is unknown and an operator has to work out what is actually
-- installed from the console alone, with no RPC to push a payload over.
---@return boolean logged false when there is no manifest to show
function M.dump_manifest()
    local ok, fingerprint = pcall(require, "launcher.fingerprint")
    if not (ok and fingerprint.manifest_lines) then return false end
    if not (M.manifest and #M.manifest > 0) then return false end
    for _, line in ipairs(fingerprint.manifest_lines(M.manifest, 3)) do
        M.info("HASH",line)
    end
    return true
end

-- Resolve the save's build identity before reporting the detected game.
-- It is included in that ONE detection line, not in a second boot banner.
---@return string id the image fingerprint this boot is running
function M.identify_build()
    local id, _, _, manifest = build_id()
    M.build_id, M.manifest = id, manifest or {}
    -- Credits are a permanent footer in the console, not a log event: an
    -- event scrolls away, and attribution should not.
    append_file(M.timestamp() .. "  I [APP] " .. M.CREDIT)
    -- The per-file manifest is deliberately NOT logged here. The build
    -- identity in the detection line tells two boots apart; per-file hashes
    -- matter only when something disagrees, and dumping them every launch
    -- put dozens of lines in front of every operator and appended them to
    -- the save's log file every time. They are a payload now:
    --     rpc.py <ip> --payload payloads/manifest.lua
    -- M.manifest stays populated in memory, so the unknown-image path and
    -- the attest method still reach it without recomputing.
    return id
end

return M
