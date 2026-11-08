-- Starting the RPC service: in a worker thread if possible, in this thread
-- if not.
--
-- The worker is the point - main blocks for any native call it makes, for
-- a console repaint, and indefinitely if the research tooling wedges it,
-- and a recovery channel that shares that fate is not one.
--
-- The in-process fallback is not a hedge against that design. It exists
-- because "console with no RPC and no FTP" is the single state this
-- project cannot recover from over the network: the save would have to be
-- re-pushed over hardware. Both paths build the same bl.rpc server from
-- the same module, so the fallback is wiring rather than a second
-- implementation.
--
-- Everything is injected, so the whole decision - including the failure
-- paths that matter most - runs offline against fakes.
local M = {}

M.CTL_CHANNEL = "bl_rpc_ctl"
M.STATUS_CHANNEL = "bl_rpc_status"
M.WORKER_PROGRAM = "bl/rpc_worker.lua"
M.RING_CAPACITY = 128 * 1024
M.READY_TIMEOUT = 8

-- Spawn the worker and wait for it to report READY.
--
-- Returns a host table, or nil plus the reason it could not start - the
-- caller falls back on nil, so every failure here must be returned rather
-- than raised.
function M.start_worker(deps)
    local thread_api = deps.thread
    if not (thread_api and thread_api.newThread and thread_api.getChannel) then
        return nil, "love.thread unavailable in this build"
    end
    local worker = deps.worker
    local ffi, call, info = deps.ffi, deps.call, deps.info

    -- The timer frequency differs between consoles (19.2 MHz on Switch 1,
    -- 31.25 MHz on Switch 2) and a worker has no reference clock of its
    -- own. Measuring it here is what keeps the worker's timeouts honest;
    -- assuming it silently scaled every one of them by 1.6.
    local hz, hz_why = worker.measure_hz(ffi, call, info.sdk_base, deps.clock, 0.25)
    if not hz then return nil, "timer calibration: " .. tostring(hz_why) end

    -- Ordering primitives for the eval rings. Without them the worker can
    -- still serve, so this is reported but not fatal.
    local sync, sync_why = deps.sync.bind(ffi, deps.call_api, info)
    if not sync then return nil, "sync primitives: " .. tostring(sync_why) end

    local capacity = deps.ring_capacity or M.RING_CAPACITY
    local ring_deps = {barrier = sync.barrier, wake = sync.wake, wait = sync.wait}
    local function ring(label)
        local region = deps.shm.create(ffi, deps.xthread.OVERHEAD + capacity, label)
        deps.xthread.format(ffi, region, capacity)
        return region
    end
    local ok_rings, request, reply = pcall(function()
        return ring("rpc-eval-request"), ring("rpc-eval-reply")
    end)
    if not (ok_rings and type(request) == "table" and type(reply) == "table") then
        return nil, "eval rings: " .. tostring(request)
    end

    -- Main's ends of the rings: it consumes requests and produces replies.
    local requests = deps.xthread.consumer(ffi, request, ring_deps)
    local replies = deps.xthread.producer(ffi, reply, ring_deps)
    if not (requests and replies) then return nil, "eval rings unusable" end

    local ctl = thread_api.getChannel(M.CTL_CHANNEL)
    local status = thread_api.getChannel(M.STATUS_CHANNEL)
    -- A previous run may have left messages behind; starting from a dirty
    -- channel would make the new worker read someone else's config.
    while ctl:peek() ~= nil do ctl:pop() end
    while status:peek() ~= nil do status:pop() end

    local offsets = {}
    for k, v in pairs(info.off) do
        if type(v) ~= "number" then return nil, "non-numeric offset " .. tostring(k) end
        offsets[#offsets + 1] = ("[%q]=%d"):format(k, v)
    end

    for _, kv in ipairs({
        {"sdk_base", info.sdk_base},
        {"off", "return {" .. table.concat(offsets, ",") .. "}"},
        {"version", info.version},
        {"port", deps.port},
        {"ip", deps.ip},
        {"build_id", deps.build_id},
        {"timer_hz", hz},
        {"barrier_offset", sync.barrier_offset},
        {"eval_request", request.address},
        {"eval_reply", reply.address},
        {"ring_capacity", capacity},
        {"eval_timeout", deps.eval_timeout},
        {"idle_timeout", deps.idle_timeout},
    }) do
        if kv[2] ~= nil then ctl:push(kv[1]) ctl:push(kv[2]) end
    end
    ctl:push("go")

    local ok_thread, thread = pcall(thread_api.newThread, M.WORKER_PROGRAM)
    if not (ok_thread and thread) then
        return nil, "newThread: " .. tostring(thread)
    end
    local ok_start, start_why = pcall(function() thread:start() end)
    if not ok_start then return nil, "thread start: " .. tostring(start_why) end

    local host = {kind = "worker", thread = thread, ctl = ctl, status = status,
                  requests = requests, replies = replies, port = deps.port,
                  timer_hz = hz, barrier_offset = sync.barrier_offset,
                  lines = {}, ready = false, stopped = false}

    -- Wait for READY. A worker that cannot bind, or whose bridge does not
    -- work in its own VM, says so here rather than failing silently later.
    local deadline = deps.clock() + (deps.ready_timeout or M.READY_TIMEOUT)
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
                return nil, message
            end
            message = status:pop()
        end
        if deps.wait then deps.wait(0.02) end
    end
    return nil, "worker did not report READY within "
        .. tostring(deps.ready_timeout or M.READY_TIMEOUT) .. "s"
end

-- Drain the worker's status channel. Called from main's tick: it is how
-- worker log lines reach the console and how the relaunch acknowledgement
-- gets back to the thread that owns relaunching.
--
-- Returns the number of lines drained.
function M.drain_status(host, on_line, budget)
    if not (host and host.status) then return 0 end
    local drained = 0
    for _ = 1, (budget or 16) do
        local message = host.status:pop()
        if message == nil then break end
        message = tostring(message)
        drained = drained + 1
        if message:find("RELAUNCH-ACK", 1, true) then
            host.relaunch_ack = true
        end
        if message:find("STOPPED", 1, true) or message:find("FATAL", 1, true) then
            host.stopped = true
        end
        if on_line then on_line(message) end
    end
    return drained
end

-- Ask the worker to report when the reply to the current request has
-- actually gone out.
--
-- An OS relaunch must not cut a connection whose reply is still unsent.
-- When RPC is in-process the server reports that directly; when it is in a
-- worker, main cannot see the socket at all, so it arms the worker and
-- waits for the acknowledgement to come back over the status channel.
function M.arm_relaunch(host)
    if not (host and host.ctl) then return false end
    host.relaunch_ack = false
    host.ctl:push("relaunch_arm")
    return true
end

function M.stop(host, reason)
    if not host then return end
    if host.ctl then pcall(function() host.ctl:push("stop") end) end
    host.stopping = reason or "stopped"
end

return M
