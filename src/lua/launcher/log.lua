-- Event log: bounded on-screen history, append-only savedata file, and an
-- abort-surviving phase breadcrumb. Build identity comes from the Lua files
-- actually installed, not git, a manual version or a boot counter.
--
-- The on-screen history and the build identity are read by other modules
-- (the console renders `lines`, the attest path reads `manifest`), so they
-- carry a contract rather than being inferred from empty initialisers.
---@class launcher.log
---@field lines string[] rendered lines, oldest first, at most `max` of them
---@field max integer
---@field manifest table[] per-file entries from launcher.fingerprint
---@field build_id string image identity, or a word saying why there is none
---@field generation integer bumped per rendered line; the frame cache key
local M = { lines = {}, max = 160, manifest = {}, build_id = "identifying",
            CREDIT = "Free and open source, download at: "..
                     "https://github.com/luminger/love2d-switch-rce" }

local stream = require("launcher.log_stream")

local LOG_FILE, PHASE_FILE = "launcher_log.txt", "launcher_phase.txt"

-- TIME. A line is CAPTURED as uptime and PRINTED as wall time.
--
-- Capturing costs one read of the monotonic frame timer: no system call, no
-- service request, and the same resolution and behaviour on every title.
-- Printing adds the wall time at uptime zero, which launcher.wallclock asks
-- the SDK for once the native bridge is up. Until that is known a line
-- prints its uptime with a leading "+", and the lines already on the screen
-- are printed again in wall time the moment it arrives.
--
-- libc's time() is deliberately not involved. It reads the real clock on
-- one supported SDK and counts seconds since boot on the others, so
-- anything built on os.time() or os.date() behaves differently per title.
--
-- The wall time at uptime zero is stored PER LINE. If the wall clock turns
-- out to have moved against the monotonic timer (a suspend the timer did not
-- count), later lines get the corrected value and earlier ones keep theirs.
--
-- ONE CLOCK IN EVERY THREAD. love.timer.getTime() reads a process-wide
-- timer: a worker that loads love.timer sees exactly the value main sees
-- (measured on every supported title). So nothing is synchronised between
-- threads. The state that owns the console fixes uptime zero as one timer
-- reading, and a worker is handed that number when it starts.
---@type number? love.timer reading at uptime zero
local zero = nil
---@type number? wall seconds at uptime zero, for lines captured from now on
local epoch = nil
---@type number? the first value `epoch` ever had; dates lines captured before it
local first_epoch = nil
-- {at = uptime seconds, epoch = wall seconds at uptime zero or nil, body = text}
---@type table[]
local records = {}

---@return number? reading love.timer now; nil in a state that has not loaded it
local function timer()
    local module = rawget(_G, "love") and love.timer
    return module and module.getTime and module.getTime() or nil
end

---@return number? zero the timer reading uptime counts from; nil before it is fixed
function M.zero() return zero end

---@return number? epoch wall seconds at uptime zero; nil until the wall clock is known
function M.epoch() return epoch end

-- Take over the clock another state already keeps: where its uptime starts
-- and, when it knows, the wall time at that moment. A worker calls this with
-- main's values, so its lines are captured on the same timeline as everyone
-- else's and its own clock calls answer what main's would.
---@param reading number a love.timer reading, as M.zero() returns
---@param wall_at_zero number? wall seconds at uptime zero, as M.epoch() returns
---@return number zero
function M.adopt_clock(reading, wall_at_zero)
    assert(type(reading) == "number", "uptime zero is a timer reading")
    assert(wall_at_zero == nil or type(wall_at_zero) == "number",
           "the wall time at uptime zero is a number")
    zero = reading
    epoch, first_epoch = wall_at_zero, wall_at_zero
    return zero
end

-- Seconds since the launcher booted, read from love.timer: monotonic, at
-- the timer's resolution, and the same value in every thread at the same
-- moment. nil means this state cannot say - it has not loaded love.timer,
-- or it is a worker that was not told where main counts from. It never
-- guesses, because a private timeline would only look like the shared one.
---@return number? seconds since this launcher booted
function M.uptime()
    local now = timer()
    if not (now and zero) then return nil end
    return now - zero
end

---@param seconds number
---@return integer hours, integer minutes, integer seconds, integer milliseconds
local function split(seconds)
    local whole = math.floor(seconds)
    return math.floor(whole / 3600), math.floor(whole / 60) % 60, whole % 60,
           math.floor((seconds - whole) * 1000)
end

-- How a capture time prints: "HH:MM:SS.mmm" UTC once the wall clock is
-- known, "+HH:MM:SS.mmm" since boot until then.
---@param at number uptime the line was captured at
---@param line_epoch number? wall seconds at uptime zero for that line
---@return string stamp
function M.stamp(at, line_epoch)
    local base = line_epoch or first_epoch
    if base then
        return ("%02d:%02d:%02d.%03d"):format(split((base + at) % 86400))
    end
    return ("+%02d:%02d:%02d.%03d"):format(split(at))
end

-- The current time as a log line captured now would print it:
-- "HH:MM:SS.mmm" UTC, or "+HH:MM:SS.mmm" of uptime before the wall clock is
-- known.
---@return string stamp the current time, as a line captured now would print
function M.timestamp()
    return M.stamp(M.uptime() or 0, epoch)
end

-- POSIX wall time now, UTC, with the timer's resolution: the SDK clock's
-- reading carried forward by uptime. The same on every supported title,
-- which os.time() is not unless the launcher has replaced it.
---@return number? seconds POSIX wall time now; nil until the wall clock is known
function M.wall()
    local at = M.uptime()
    if not (epoch and at) then return nil end
    return epoch + at
end

-- The wall clock may disagree with the monotonic timer by its own
-- resolution (it is read in whole seconds), so only a real jump moves it.
local WALL_JUMP_SECONDS = 2

-- Tell the log what the wall time is NOW. The first call dates every line
-- already captured; a later one only matters when the wall clock has moved
-- against the monotonic timer, and then it applies to lines from here on.
---@param now number POSIX seconds, UTC
---@return number drift seconds the wall clock moved against the timer; 0 the first time
function M.set_wall(now)
    local at = M.uptime() or 0
    local measured = now - at
    if not epoch then
        epoch, first_epoch = measured, measured
        stream.set_epoch(epoch)
        for i, entry in ipairs(records) do
            M.lines[i] = M.stamp(entry.at, entry.epoch) .. "  " .. entry.body
        end
        M.generation = M.generation + 1
        return 0
    end
    local drift = measured - epoch
    if math.abs(drift) >= WALL_JUMP_SECONDS then
        epoch = measured
        -- Whoever stamps lines for followers prints the corrected time too.
        stream.set_epoch(epoch)
    end
    return drift
end

-- One captured line, into the ring.
---@param at number uptime it was captured at
---@param body string "L [FACILITY] text"
---@return string line as printed
local function record(at, body)
    records[#records + 1] = {at = at, epoch = epoch, body = body}
    local line = M.stamp(at, epoch) .. "  " .. body
    M.lines[#M.lines + 1] = line
    while #records > M.max do
        table.remove(records, 1)
        table.remove(M.lines, 1)
    end
    M.generation = M.generation + 1
    return line
end

-- What followers are served: the lines every state has published since the
-- last call, numbered where they were published and stamped here, the way
-- the console stamps them. Called by the one state that serves followers;
-- a line it takes is gone from the stream.
--
-- A line is stamped with the wall time as it is known NOW, which is within
-- one pass of the server's loop of when it was captured. One from a state
-- that had no clock carries no capture time and is dated on arrival.
---@param budget integer? lines at most this call; 64 by default
---@return launcher.log_stream.line[] lines oldest first, empty when nothing is new
function M.take_published(budget)
    local lines = {}
    local wall_at_zero = stream.epoch()
    for index, item in ipairs(stream.drain(budget)) do
        local at = item.at or M.uptime() or 0
        lines[index] = {seq = item.seq,
                        text = M.stamp(at, wall_at_zero) .. "  " .. item.body}
    end
    return lines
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
function M.claim_console()
    M.owns_console = true
    -- Uptime starts where the console's owner starts, once.
    zero = zero or timer()
end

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
        -- A line carries the uptime it was captured at, on this timeline,
        -- so it is dated by when it happened and not by when the screen got
        -- round to it. One from a state that had no clock yet carries none
        -- and is dated on arrival.
        local captured, body = tostring(line):match("^([%d.]*)\t(.*)$")
        record(tonumber(captured) or M.uptime() or 0, body or tostring(line))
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
    local at = M.uptime()
    for line in (msg .. "\n"):gmatch("(.-)\n") do
        local body = ("%s [%s] %s"):format(level,facility,line)
        -- For followers, from THIS state and not by way of main: a line a
        -- worker logs is with the RPC server whether or not the main
        -- thread ever runs again (launcher.log_stream).
        stream.publish(at, body)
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
                    thread.getChannel(M.SINK):push(
                        (at and ("%.3f"):format(at) or "") .. "\t" .. body)
                end)
            end
        end
        if not handed_over then
            append_file(record(at or 0, body))
        end
    end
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
    --     loverce run <ip> --payload payloads/manifest.lua
    -- M.manifest stays populated in memory, so the unknown-image path and
    -- the attest method still reach it without recomputing.
    return id
end

return M
