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
-- re-pushed over hardware. Both paths build the same launcher.rpc server from
-- the same module, so the fallback is wiring rather than a second
-- implementation.
--
-- Everything is injected, so the whole decision - including the failure
-- paths that matter most - runs offline against fakes.
local worker_host = require("launcher.worker_host")

local M = {}

-- The RPC worker cannot resolve the image from its shimmed present function.
-- Carry the selected profile's exact byte gates alongside its offsets.
---@param signatures table<string, string[]>? accepted encodings by gadget key
---@return string chunk the table as Lua source
local function signature_chunk(signatures)
    local entries = {}
    for key, encodings in pairs(signatures or {}) do
        if type(key) ~= "string" or type(encodings) ~= "table" then
            return nil, "invalid signature entry"
        end
        local values = {}
        for index, hex in ipairs(encodings) do
            if type(hex) ~= "string" or #hex == 0 or #hex % 2 ~= 0
               or not hex:match("^[0-9a-f]+$") then
                return nil, "invalid signature encoding for " .. key
            end
            values[index] = ("%q"):format(hex)
        end
        if #values == 0 then return nil, "empty signature list for " .. key end
        entries[#entries + 1] = ("[%q]={%s}"):format(key, table.concat(values, ","))
    end
    table.sort(entries)
    return "return {" .. table.concat(entries, ",") .. "}"
end

M.CTL_CHANNEL = "launcher_rpc_ctl"
M.STATUS_CHANNEL = "launcher_rpc_status"
M.WORKER_PROGRAM = "launcher/rpc_worker.lua"
M.RING_CAPACITY = 128 * 1024

-- Spawn the worker and wait for it to report READY.
--
-- Returns a host table, or nil plus the reason it could not start - the
-- caller falls back on nil, so every failure here must be returned rather
-- than raised.
---@param deps table love.thread as deps.thread, ffi, the native call pair
---                  (call and call_api), resolved image info, the worker,
---                  sync, shared_memory and cross_thread modules, a clock,
---                  and the service's port, ip, build_id and timeouts
---@return table? host worker host as launcher.worker_host.start built it,
---                    with this service's ring ends and timing attached
---@return string? reason why the worker could not be started
---@return string[]? lines status lines the worker emitted before failing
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
    local hz, hz_why = worker.measure_hz(ffi, call, info.sdk_base, deps.clock, 0.25, info.version)
    if not hz then return nil, "timer calibration: " .. tostring(hz_why) end

    -- Ordering primitives for the eval rings. The rings ARE the worker's
    -- transport, so without them there is nothing to serve over and the
    -- worker does not start. That is not fatal to the launcher: the caller
    -- degrades to serving RPC from the main thread, loudly. The comment
    -- here used to claim the worker could still serve, which the next line
    -- has always contradicted.
    local sync, sync_why = deps.sync.bind(ffi, deps.call_api, info)
    if not sync then return nil, "sync primitives: " .. tostring(sync_why) end

    local capacity = deps.ring_capacity or M.RING_CAPACITY
    local ring_deps = {barrier = sync.barrier, wake = sync.wake, wait = sync.wait}
    ---@param label string shared-memory label, for diagnostics
    ---@return table region formatted ring region, with address and size
    local function ring(label)
        local region = deps.shared_memory.create(ffi, deps.cross_thread.OVERHEAD + capacity, label)
        deps.cross_thread.format(ffi, region, capacity)
        return region
    end
    ---@return table request the request ring's region
    ---@return table reply the reply ring's region
    local ok_rings, request, reply = pcall(function()
        return ring("rpc-eval-request"), ring("rpc-eval-reply")
    end)
    if not (ok_rings and type(request) == "table" and type(reply) == "table") then
        return nil, "eval rings: " .. tostring(request)
    end

    -- Main's ends of the rings: it consumes requests and produces replies.
    local requests = deps.cross_thread.consumer(ffi, request, ring_deps)
    local replies = deps.cross_thread.producer(ffi, reply, ring_deps)
    if not (requests and replies) then return nil, "eval rings unusable" end

    local offsets = {}
    for k, v in pairs(info.off) do
        if type(v) ~= "number" then return nil, "non-numeric offset " .. tostring(k) end
        offsets[#offsets + 1] = ("[%q]=%d"):format(k, v)
    end
    local signatures, sig_why = signature_chunk(info.signatures)
    if not signatures then return nil, sig_why end

    local host, why, lines = worker_host.start(deps, {
        program = M.WORKER_PROGRAM,
        ctl = M.CTL_CHANNEL,
        status = M.STATUS_CHANNEL,
        -- These pairs are what the worker reads back off the control
        -- channel before "go"; launcher/rpc_worker.lua consumes them.
        config = {
            {"sdk_base", info.sdk_base},
            -- The rest of the resolved image travels with it, so a
            -- worker's image IS main's image rather than a subset that
            -- happens to be enough for sockets. main_base because only a
            -- state holding the real anchor can derive it - a worker's own
            -- present is the bridge's shim, so subtracting from it yields a
            -- wrong base without saying so. The application id and save
            -- identity because a save cannot be opened, nor a save's
            -- contents judged, without knowing which title owns it.
            {"main_base", info.main_base},
            {"app_id", info.app_id},
            {"identity", info.identity},
            {"profile", info.profile},
            {"off", "return {" .. table.concat(offsets, ",") .. "}"},
            {"signatures", signatures},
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

-- Status drain and stop use the ordinary worker-host discipline. There is
-- no title-exit acknowledgement channel or hidden relaunch control.
M.drain_status = worker_host.drain_status
M.stop = worker_host.stop

return M
