-- Spawning a service worker and keeping in touch with it.
--
-- The parts that are the same whichever service is being hosted: hand the
-- configuration across, start the thread, wait for it to say READY rather
-- than assume it, drain its status channel from main's tick, and stop it
-- in a way that releases its listeners.
--
-- Everything is injected, so the failure paths - which are the ones that
-- matter, since a caller falls back to in-process on nil - run offline.
local M = {}

M.READY_TIMEOUT = 8

-- Start a worker.
--
-- spec.program   the thread program's path in the save
-- spec.ctl       control channel name
-- spec.status    status channel name
-- spec.config    array of {key, value} pairs; nil values are skipped
--
-- Returns a host table, or nil plus the reason. Every failure is
-- RETURNED, never raised: the caller's fallback depends on it.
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
    ctl:push("go")

    local ok_thread, thread = pcall(thread_api.newThread, spec.program)
    if not (ok_thread and thread) then
        return nil, "newThread: " .. tostring(thread)
    end
    local ok_start, start_why = pcall(function() thread:start() end)
    if not ok_start then return nil, "thread start: " .. tostring(start_why) end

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
function M.stop(host, reason)
    if not host then return end
    if host.ctl then pcall(function() host.ctl:push("stop") end) end
    host.stopping = reason or "stopped"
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
function M.stopped(host, on_line)
    if not host then return true end
    M.drain_status(host, on_line)
    return host.stopped == true
end

return M
