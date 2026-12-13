-- Lua's own clock functions, made to mean the same thing on every title.
--
-- Untouched, they do not. os.time() and os.date() go through libc's time(),
-- which is the real clock on one supported SDK and seconds since boot on the
-- others; os.clock() answers a constant -1e-06 because the C library's
-- clock() has nothing behind it. Code written against one title then
-- quietly misbehaves on the next.
--
-- So the launcher answers them itself, from the one clock it keeps
-- (launcher.log: uptime from love.timer, plus the wall time the SDK reported
-- for uptime zero). love.timer needs no such help: getTime, getDelta, getFPS
-- and sleep behave identically on every supported title, in main and in a
-- worker that has loaded it.
--
--   os.time()       whole seconds of wall time, UTC. Until the wall clock is
--                   known it is seconds since the launcher booted, which is
--                   what most titles answered natively.
--   os.time(table)  unchanged: that is calendar arithmetic, not a clock.
--   os.date(f)      formats os.time() as above; os.date(f, t) is unchanged.
--   os.clock()      seconds since the launcher booted, with the timer's
--                   resolution. Not CPU time, which this platform does not
--                   report; differences between two readings are what the
--                   function is used for, and those are right.
--
-- This runs only in a state the launcher owns. A game started through the
-- boot passthrough never sees it.
local M = {}

---@param target table the `os` table of this Lua state
---@param log launcher.log the clock: uptime() and epoch()
---@return table target
function M.install(target, log)
    local real_time, real_date = target.time, target.date
    ---@param when table? a calendar table, as os.time takes
    ---@return integer seconds
    function target.time(when)
        if when ~= nil then return real_time(when) end
        return math.floor((log.epoch() or 0) + (log.uptime() or 0))
    end
    ---@param format string? as os.date takes; "%c" when omitted
    ---@param when number? seconds to format; now when omitted
    ---@return string|table formatted
    function target.date(format, when)
        return real_date(format or "%c", when or target.time())
    end
    ---@return number seconds since the launcher booted
    function target.clock()
        return log.uptime() or 0
    end
    return target
end

return M
