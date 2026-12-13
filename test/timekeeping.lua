-- Timekeeping: the monotonic clock every line is captured in, the wall
-- clock lines are printed in, how a worker shares both, and the Lua clock
-- functions built on them.
--
-- The contract under test is that NOTHING here depends on libc's clock,
-- which is the part that differs between titles: capture reads love.timer,
-- and the wall time comes from one SDK reading handed in from outside.
---@param T table|{check: fun(string, any, any?): nil}
---@param H table
---@return nil
return function(T, H)
    local check = T.check
    local ffi = require("ffi")

    -- Another Lua state's copy of the log module: its own upvalues, the same
    -- process-wide love.timer and the same console sink. That is exactly what
    -- a worker VM has.
    ---@return launcher.log log
    local function another_state()
        return assert(loadfile("src/lua/launcher/log.lua"))()
    end

    -- 2026-12-13 00:00:00 UTC.
    local MIDNIGHT = 1797120000

    -- ------------------------------------------------- the monotonic clock
    local log = require("launcher.log")
    H.clock = 100
    check("a state that has not been told where uptime starts cannot say",
          log.uptime() == nil and log.zero() == nil)
    log.claim_console()
    check("the console's owner starts uptime at the timer reading it boots on",
          log.zero() == 100 and log.uptime() == 0)
    H.clock = 103.25
    check("uptime is the timer's own difference, to its resolution",
          log.uptime() == 3.25)
    log.claim_console()
    check("claiming the console again does not move uptime zero",
          log.zero() == 100 and log.uptime() == 3.25)

    -- Capture must not touch libc's clock at all.
    local real_time, real_clock, real_date = os.time, os.clock, os.date
    ---@return nil
    local function forbidden() error("libc clock consulted", 2) end
    os.time, os.clock, os.date = forbidden, forbidden, forbidden
    local captured = pcall(log.info, "APP", "first")
    local stamped = pcall(log.timestamp)
    os.time, os.clock, os.date = real_time, real_clock, real_date
    check("capturing and stamping a line never consults libc's clock",
          captured and stamped)
    check("before the wall clock is known a line prints its uptime, marked +",
          log.lines[1] == "+00:00:03.250  I [APP] first")
    check("the save's log carries the line as the screen shows it",
          H.log() == "+00:00:03.250  I [APP] first\n")

    H.clock = 100 + 3723.5
    check("uptime prints hours, minutes, seconds and milliseconds",
          log.timestamp() == "+01:02:03.500")
    H.clock = 100 + 100 * 3600
    check("uptime past 99 hours keeps counting rather than wrapping",
          log.timestamp() == "+100:00:00.000")
    check("stamps never run backwards as the timer advances",
          ---@return boolean
          (function()
              local previous = -1
              for step = 0, 50 do
                  H.clock = 100 + step * 0.037
                  local at = assert(log.uptime())
                  if at < previous then return false end
                  previous = at
              end
              return true
          end)())

    -- ------------------------------------------------------------ workers
    H.clock = 105
    local worker = another_state()
    check("a worker has the timer but no timeline of its own",
          worker.uptime() == nil and worker.zero() == nil)
    worker.info("RPC", "before the clock was handed over")
    H.clock = 110
    log.drain_sink()
    check("a line captured without a clock is dated when it arrives",
          log.lines[#log.lines] == "+00:00:10.000  I [RPC] before the clock was handed over")

    worker.adopt_clock(assert(log.zero()), log.epoch())
    H.clock = 120
    check("a worker handed main's zero reads the same uptime as main",
          worker.uptime() == log.uptime() and worker.uptime() == 20)
    worker.info("RPC", "captured in the worker")
    H.clock = 125
    log.info("APP", "captured on main, later")
    log.drain_sink()
    check("a worker's line is dated by when it was captured, not when it arrived",
          log.lines[#log.lines] == "+00:00:20.000  I [RPC] captured in the worker"
          and log.lines[#log.lines - 1] == "+00:00:25.000  I [APP] captured on main, later")
    check("a worker keeps no copy of its lines and writes no file",
          #worker.lines == 0 and not H.log():find("captured in the worker", 1, true))

    -- ------------------------------------------------------ the wall clock
    check("there is no wall time before the SDK has been asked",
          log.wall() == nil and log.epoch() == nil)
    local generation = log.generation
    local file_before = H.log()
    -- Uptime is 25; the SDK says it is 01:00:25.
    local drift = log.set_wall(MIDNIGHT + 3600 + 25)
    check("the first reading fixes the wall time at uptime zero",
          drift == 0 and log.epoch() == MIDNIGHT + 3600)
    check("every line already captured is printed again in wall time",
          log.lines[1] == "01:00:03.250  I [APP] first"
          and log.lines[#log.lines] == "01:00:20.000  I [RPC] captured in the worker")
    check("the console is told to repaint", log.generation > generation)
    check("what was already written to the save is left as written",
          H.log() == file_before)

    H.clock = 140
    log.info("APP", "after the wall clock")
    check("a new line prints wall time on the screen and in the save",
          log.lines[#log.lines] == "01:00:40.000  I [APP] after the wall clock"
          and H.log():find("\n01:00:40.000  I [APP] after the wall clock\n", 1, true) ~= nil)
    check("wall time is the SDK's reading carried forward by the timer",
          log.wall() == MIDNIGHT + 3600 + 40 and log.timestamp() == "01:00:40.000")

    worker.adopt_clock(assert(log.zero()), log.epoch())
    check("a worker handed the wall time answers what main answers",
          worker.wall() == log.wall() and worker.timestamp() == log.timestamp())

    -- The SDK reports whole seconds, so a reading can sit up to a second off
    -- the timer without anything having happened.
    drift = log.set_wall(MIDNIGHT + 3600 + 40 + 0.9)
    check("a reading within the clock's own resolution moves nothing",
          math.abs(drift - 0.9) < 1e-6 and log.epoch() == MIDNIGHT + 3600
          and log.timestamp() == "01:00:40.000")

    -- A suspend the timer did not count: ten minutes pass on the wall only.
    local before_suspend = log.lines[#log.lines]
    drift = log.set_wall(MIDNIGHT + 3600 + 40 + 600)
    check("a wall clock that ran ahead of the timer reports by how much",
          drift == 600)
    H.clock = 141
    log.info("APP", "after the suspend")
    check("lines after a suspend carry the corrected wall time",
          log.lines[#log.lines] == "01:10:41.000  I [APP] after the suspend")
    check("lines from before the suspend keep the time they happened at",
          log.lines[#log.lines - 1] == before_suspend
          and log.lines[1] == "01:00:03.250  I [APP] first")

    -- An operator setting the console's clock back an hour.
    drift = log.set_wall(MIDNIGHT + 41 + 600)
    H.clock = 142
    check("a wall clock set back is followed too",
          drift == -3600 and log.timestamp() == "00:10:42.000")

    -- Past midnight the stamp wraps; the date is not part of it.
    do
        local night = another_state()
        H.clock = 500
        night.claim_console()
        night.set_wall(MIDNIGHT + 86400 - 1)
        H.clock = 502.5
        check("a stamp wraps at midnight UTC", night.timestamp() == "00:00:01.500")
    end

    -- The ring evicts, and the captured times must stay with their lines.
    do
        local small = another_state()
        H.clock = 900
        small.claim_console()
        small.max = 3
        for step = 1, 5 do
            H.clock = 900 + step
            small.info("APP", "line " .. step)
        end
        small.set_wall(MIDNIGHT + 5)
        check("eviction keeps each remaining line with its own capture time",
              #small.lines == 3
              and small.lines[1] == "00:00:03.000  I [APP] line 3"
              and small.lines[3] == "00:00:05.000  I [APP] line 5")
    end

    -- ------------------------------------- the SDK border: launcher.wallclock
    do
        local wallclock = require("launcher.wallclock")
        local offsets = require("launcher.offsets")
        local info = {sdk_base = 0x10000000,
                      off = {time_initialized = 0x100, time_now = 0x200}}
        -- A stand-in SDK: what IsInitialized answers, what GetCurrentTime
        -- answers and writes, and whether each was called.
        local sdk = {initialized = 1, result = 0, seconds = 1797187857, calls = {}}
        ---@param ret string
        ---@param args string[]
        ---@param address integer
        ---@return function fn
        local function declare(ret, args, address)
            if address == info.sdk_base + 0x100 then
                ---@return integer
                return function() sdk.calls[#sdk.calls + 1] = "initialized"; return sdk.initialized end
            end
            assert(address == info.sdk_base + 0x200 and ret == "uint32_t" and #args == 1)
            ---@param out ffi.cdata*
            ---@return integer result
            return function(out)
                sdk.calls[#sdk.calls + 1] = "current"
                ffi.cast("int64_t *", out)[0] = sdk.seconds
                return sdk.result
            end
        end

        local none, why = wallclock.bind(ffi, {sdk_base = 1, off = {}}, declare)
        check("an image that declares no clock offsets gets a reason, not a guess",
              none == nil and tostring(why):find("declares no time_initialized", 1, true) ~= nil)

        local now = assert(wallclock.bind(ffi, info, declare))
        check("an initialised nn::time is read through GetCurrentTime",
              now() == 1797187857
              and sdk.calls[1] == "initialized" and sdk.calls[2] == "current")

        -- IsInitialized returns a C bool: only the low byte means anything.
        sdk.calls, sdk.initialized = {}, 0xffffff00
        local seconds, reason = now()
        check("an uninitialised nn::time is a reason, and GetCurrentTime is not called",
              seconds == nil and tostring(reason):find("not initialised", 1, true) ~= nil
              and #sdk.calls == 1)
        sdk.initialized = 0x7f000001
        check("garbage above a true bool's low byte is still true", now() == 1797187857)

        sdk.result = 0x74
        seconds, reason = now()
        check("a failing GetCurrentTime reports its Result",
              seconds == nil and tostring(reason):find("0x74", 1, true) ~= nil)
        sdk.result, sdk.seconds = 0, 0
        seconds, reason = now()
        check("a clock that reports no time is refused",
              seconds == nil and tostring(reason):find("no time", 1, true) ~= nil)

        check("every supported image declares the SDK clock",
              ---@return boolean
              (function()
                  for _, profile in ipairs(offsets.profiles) do
                      local declared = offsets.require(
                          {sdk_base = 1, off = profile.sdk},
                          {"time_initialized", "time_now"})
                      if not declared then return false end
                      if profile.sdk.time_initialized == profile.sdk.time_now then return false end
                  end
                  return #offsets.profiles > 0
              end)())
    end

    -- --------------------------------- Lua's clock functions: launcher.stdtime
    do
        local stdtime = require("launcher.stdtime")
        local clock = another_state()
        H.clock = 2000
        clock.claim_console()
        -- The state's own os table, whose time() must never be asked for
        -- "now": that is the libc clock that differs per title.
        local libc_now = 0
        local target = {
            ---@param when table?
            ---@return integer
            time = function(when)
                if when == nil then libc_now = libc_now + 1; return 27 end
                return real_time(when)
            end,
            date = real_date,
            ---@return number
            clock = function() return -1e-06 end}
        stdtime.install(target, clock)

        H.clock = 2012.75
        check("before the wall clock is known os.time() is seconds since boot",
              target.time() == 12)
        check("os.clock() is uptime at the timer's resolution",
              target.clock() == 12.75)
        clock.set_wall(1797187857 + 12.75)
        H.clock = 2014
        check("os.time() is the wall clock once it is known",
              target.time() == 1797187857 + 14)
        check("os.date() formats that wall time",
              target.date("!%Y-%m-%d %H:%M:%S") == "2026-12-13 18:51:11")
        check("os.date(format, time) formats the time it was given",
              target.date("!%Y-%m-%d %H:%M:%S", MIDNIGHT) == "2026-12-13 00:00:00")
        check("os.time(table) is still calendar arithmetic",
              target.time({year = 2026, month = 12, day = 13, hour = 12})
              == real_time({year = 2026, month = 12, day = 13, hour = 12}))
        check("libc's clock is never asked what time it is", libc_now == 0)
    end

    -- --------------------------- the threading primitives carry the clock
    -- Nothing a service host does: worker_host.start sends it with every
    -- worker's config, and worker.receive_config takes it over on the other
    -- side. A worker written tomorrow gets it without asking.
    do
        H.reset_modules()
        local main_log = require("launcher.log")
        H.clock = 3000
        main_log.claim_console()
        main_log.set_wall(MIDNIGHT + 7)
        local zero, epoch = main_log.zero(), main_log.epoch()

        -- A thread that reports READY as soon as it is started.
        local threads = {
            getChannel = love.thread.getChannel,
            ---@return table thread
            newThread = function()
                return {
                    ---@return nil
                    start = function() love.thread.getChannel("probe_status"):push("READY") end}
            end}
        local host = require("launcher.worker_host").start(
            {thread = threads,
             ---@return number
             clock = function() return H.clock end},
            {program = "launcher/some_new_worker.lua", ctl = "probe_ctl",
             status = "probe_status", config = {{"port", 1234}}})
        check("a worker with no clock in its own config still starts", host ~= nil)

        -- The other side: a fresh state, which knows nothing yet.
        H.reset_modules()
        local worker_log = require("launcher.log")
        check("the worker's state starts with no timeline",
              worker_log.zero() == nil and worker_log.uptime() == nil)
        local cfg = require("launcher.worker").receive_config(
            love.thread.getChannel("probe_ctl"), {"port"})
        check("the worker's own config arrives untouched", cfg and cfg.port == 1234)
        H.clock = 3003.5
        check("receiving its config puts a worker on main's timeline",
              worker_log.zero() == zero and worker_log.uptime() == 3.5)
        check("and gives it main's wall time",
              worker_log.epoch() == epoch and worker_log.wall() == MIDNIGHT + 10.5)
        check("and replaces Lua's clock functions in that state",
              os.time() == MIDNIGHT + 10 and os.clock() == 3.5
              and os.date("!%H:%M:%S") == "00:00:10")

        -- A main that has not read the wall clock yet sends what it has.
        H.install(); H.reset_modules()
        local early = require("launcher.log")
        H.clock = 50
        early.claim_console()
        require("launcher.worker_host").start(
            {thread = threads,
             ---@return number
             clock = function() return H.clock end},
            {program = "p", ctl = "probe_ctl", status = "probe_status", config = {}})
        H.reset_modules()
        require("launcher.worker").receive_config(love.thread.getChannel("probe_ctl"))
        H.clock = 52
        local late = require("launcher.log")
        check("a worker started before the wall clock was read still shares uptime",
              late.uptime() == 2 and late.wall() == nil and os.time() == 2)
    end

    -- ----------------------------------------------- nothing else keeps time
    do
        local offenders = {}
        local listing = assert(io.popen("ls src/lua/*.lua src/lua/launcher/*.lua"))
        for path in listing:lines() do
            if not path:find("stdtime.lua", 1, true) then
                local file = assert(io.open(path))
                local source = file:read("*a")
                file:close()
                -- Comments may name these functions; calls may not exist.
                local code = source:gsub("%-%-[^\n]*", "")
                if code:find("os%.time%s*%(") or code:find("os%.clock%s*%(")
                   or code:find("os%.date%s*%(%s*[\"'][^\"']*[\"']%s*%)") then
                    offenders[#offenders + 1] = path
                end
            end
        end
        listing:close()
        check("no launcher module reads libc's clock",
              #offenders == 0, table.concat(offenders, ", "))
    end
end
