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
local worker_host = require("bl.worker_host")

local M = {}

M.CTL_CHANNEL = "bl_rpc_ctl"
M.STATUS_CHANNEL = "bl_rpc_status"
M.WORKER_PROGRAM = "bl/rpc_worker.lua"
M.RING_CAPACITY = 128 * 1024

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

    local offsets = {}
    for k, v in pairs(info.off) do
        if type(v) ~= "number" then return nil, "non-numeric offset " .. tostring(k) end
        offsets[#offsets + 1] = ("[%q]=%d"):format(k, v)
    end

    local host, why, lines = worker_host.start(deps, {
        program = M.WORKER_PROGRAM,
        ctl = M.CTL_CHANNEL,
        status = M.STATUS_CHANNEL,
        config = {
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
        }})
    if not host then return nil, why, lines end

    host.kind = "worker"
    host.requests, host.replies = requests, replies
    host.port = deps.port
    host.timer_hz = hz
    host.barrier_offset = sync.barrier_offset
    return host
end

-- Status drain and stop are the generic ones; the relaunch marker is the
-- only line rpc_host itself has to understand.
function M.drain_status(host, on_line, budget)
    return worker_host.drain_status(host, function(line)
        if line:find("RELAUNCH-ACK", 1, true) then host.relaunch_ack = true end
        if on_line then on_line(line) end
    end, budget)
end

M.stop = worker_host.stop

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

return M
