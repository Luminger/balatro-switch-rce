-- Spawning a service worker and keeping in touch with it.
--
-- The parts that are the same whichever service is being hosted: hand the
-- configuration across, start the thread, wait for it to say READY rather
-- than assume it, drain its status channel from main's tick, and stop it
-- in a way that releases its listeners.
--
-- Everything is injected, so the failure paths - which are the ones that
-- matter, since a caller reports a network error on nil and retries - run
-- offline.
local M = {}

-- EVERY THREAD EVER STARTED, HELD FOR THE LIFE OF THE PROCESS.
--
-- A love.thread Thread is a refcounted engine object, and its native
-- thread's exit path still uses it after the body returns: the engine's
-- trampoline calls the body, then takes a mutex that lives INSIDE that
-- object to record that it is no longer running. So the last Lua reference
-- disappearing while the thread is on its way out frees memory the exiting
-- thread is about to use.
--
-- That failure is silent and looks like something else entirely. The heap
-- reuses the freed object immediately, so the exiting thread reads whatever
-- landed there and branches through it: observed as faults at address 0 and
-- at addresses that are readable ASCII - fragments of Lua strings that had
-- been allocated into the dead Thread's memory. Nothing in the report
-- mentions threads, and the backtrace holds only the engine's trampoline,
-- because a LuaJIT frame does not appear in a native backtrace at all.
--
-- Anchoring costs one table slot per worker for the life of the process,
-- which is the only lifetime that is honest here: a caller cannot know
-- whether a thread it stopped has finished leaving.
local anchored = {}

M.READY_TIMEOUT = 8

-- Everything this module reaches outside itself. `thread` is optional
-- because a build without love.thread is precisely the case that has to
-- be reported rather than crashed on.
---@class launcher.worker_host.deps
---@field thread love.thread? nil in a build without love.thread
---@field clock fun(): number monotonic seconds
---@field wait? fun(seconds: number) sleep between READY polls
---@field on_status? fun(line: string): any each status line as it arrives
---@field ready_timeout? number seconds to wait for READY; M.READY_TIMEOUT by default

-- Main's handle on a started worker.
--
-- The shape is open because the service host that spawned it attaches its
-- own state - ports, eval rings, the filesystem lock - to this same
-- table. launcher.rpc_host and launcher.ftp_host own those fields.
---@class launcher.worker_host.host
---@field thread love.Thread
---@field ctl love.Channel
---@field status love.Channel
---@field program string the thread program this worker runs
---@field lines string[] status lines seen so far
---@field ready boolean the worker reported READY
---@field stopped boolean the worker confirmed STOPPED, or went FATAL
---@field stopping string? why a stop was requested, once one has been
---@field [string] any attached by the spawning service host

-- What to start. The config pairs cross the control channel in order,
-- because this port's Thread:start() forwards no varargs into the chunk.
---@class launcher.worker_host.spec
---@field program string the thread program's path in the save
---@field ctl string control channel name
---@field status string status channel name
---@field config table[] {key, value} pairs; nil values are skipped

-- Start a worker.
--
-- spec.program   the thread program's path in the save
-- spec.ctl       control channel name
-- spec.status    status channel name
-- spec.config    array of {key, value} pairs; nil values are skipped
--
-- Returns a host table, or nil plus the reason. Every failure is
-- RETURNED, never raised: the caller reports it as a network error.
---@param deps launcher.worker_host.deps
---@param spec launcher.worker_host.spec
---@return launcher.worker_host.host? host
---@return string? reason
---@return string[]? lines status lines seen before the failure
function M.start(deps, spec)
    local thread_api = deps.thread
    if not (thread_api and thread_api.newThread and thread_api.getChannel) then
        return nil, "love.thread unavailable in this build"
    end

    local ctl = thread_api.getChannel(spec.ctl)
    local status = thread_api.getChannel(spec.status)
    -- A previous run may have left messages behind. Starting from a dirty
    -- channel would let the new worker read someone else's configuration,
    -- or let a stale READY stand in for this one's.
    while ctl:peek() ~= nil do ctl:pop() end
    while status:peek() ~= nil do status:pop() end

    for _, kv in ipairs(spec.config) do
        if kv[2] ~= nil then ctl:push(kv[1]) ctl:push(kv[2]) end
    end
    -- The clock goes to EVERY worker, not just the ones whose service host
    -- remembered to ask: where this state counts uptime from and, once the
    -- SDK has been read, the wall time at that moment. worker.receive_config
    -- takes it over on the other side, so a thread started through here
    -- tells the same time as main from its first line.
    local log = require("launcher.log")
    for _, kv in ipairs({{"uptime_zero", log.zero()}, {"wall_epoch", log.epoch()}}) do
        if kv[2] ~= nil then ctl:push(kv[1]) ctl:push(kv[2]) end
    end
    ctl:push("go")

    local ok_thread, thread = pcall(thread_api.newThread, spec.program)
    if not (ok_thread and thread) then
        return nil, "newThread: " .. tostring(thread)
    end
    ---@return nil
    local ok_start, start_why = pcall(function() thread:start() end)
    if not ok_start then return nil, "thread start: " .. tostring(start_why) end

    anchored[#anchored + 1] = thread

    local host = {thread = thread, ctl = ctl, status = status,
                  program = spec.program, lines = {}, ready = false,
                  stopped = false}

    -- Wait for READY. A worker that cannot bind its port, or whose bridge
    -- does not work in its own VM, says so here rather than failing
    -- silently later and leaving the caller believing it is served.
    local timeout = deps.ready_timeout or M.READY_TIMEOUT
    local deadline = deps.clock() + timeout
    while deps.clock() < deadline do
        local message = status:pop()
        while message ~= nil do
            message = tostring(message)
            host.lines[#host.lines + 1] = message
            if deps.on_status then deps.on_status(message) end
            if message:find("READY", 1, true) then
                host.ready = true
                return host
            end
            if message:find("FATAL", 1, true) then
                return nil, message, host.lines
            end
            message = status:pop()
        end
        if deps.wait then deps.wait(0.02) end
    end
    return nil, ("worker did not report READY within %ss"):format(timeout),
           host.lines
end

-- Drain the worker's status channel. Called from main's tick, so it is
-- bounded: this is the thread that draws.
--
-- on_line sees each line; a returned marker lets a caller react to
-- specific ones without this module knowing what they mean.
---@param host launcher.worker_host.host? nothing to drain when nil
---@param on_line? fun(line: string): any
---@param budget? integer lines to take this call; 16 by default
---@return integer drained
function M.drain_status(host, on_line, budget)
    if not (host and host.status) then return 0 end
    local drained = 0
    for _ = 1, (budget or 16) do
        local message = host.status:pop()
        if message == nil then break end
        message = tostring(message)
        drained = drained + 1
        if message:find("STOPPED", 1, true) or message:find("FATAL", 1, true) then
            host.stopped = true
        end
        if on_line then on_line(message) end
    end
    return drained
end

-- Ask the worker to stop. It releases its own listeners, which matters:
-- a leaked listener holds its port until the process genuinely restarts.
--
-- This only REQUESTS the stop. A worker mid-step does not see the
-- request until its loop comes round, so anything that needs the port
-- afterwards must wait for await_stop rather than assume.
---@param host launcher.worker_host.host?
---@param reason string? recorded as host.stopping; "stopped" by default
---@return nil
function M.stop(host, reason)
    if not host then return end
    ---@return nil
    if host.ctl then pcall(function() host.ctl:push("stop") end) end
    host.stopping = reason or "stopped"
end

-- How many threads this VM is holding. A count that grows across restarts
-- of one worker is a worker being respawned without its predecessor ever
-- leaving, which is the state every multi-thread crash in this project
-- started from.
---@return integer count threads anchored by this VM
function M.anchored() return #anchored end

-- Is this thread's native thread still inside the engine?
--
-- Asked of the thread object rather than of the status channel, because a
-- worker that said its last word is not the same as a worker that has
-- finished leaving - and it is the leaving that the next spawn has to wait
-- for. A build without this on the thread object reports nil rather than
-- guessing: an unanswerable question must not read as "gone".
---@param host launcher.worker_host.host?
---@return boolean? running nil when the build cannot answer
function M.running(host)
    if not (host and host.thread) then return false end
    if type(host.thread.isRunning) ~= "function" then return nil end
    local ok, answer = pcall(function() return host.thread:isRunning() end)
    if not ok then return nil end
    return answer == true
end

-- Has the worker confirmed it is gone?
--
-- The confirmation matters because of what comes next: respawning on the
-- same port. Bind it while the old worker still holds it and the new one
-- fails, which on a rebind would silently cost the service it was trying
-- to restore.
--
-- Non-blocking - it drains whatever has arrived and reports. The caller
-- polls it from its own tick rather than sleeping on it, because that
-- caller is the thread that draws.
---@param host launcher.worker_host.host? nil counts as gone
---@param on_line? fun(line: string): any
---@return boolean stopped
function M.stopped(host, on_line)
    if not host then return true end
    M.drain_status(host, on_line)
    return host.stopped == true
end

return M
