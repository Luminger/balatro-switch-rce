-- Starting the FTP service in a worker thread, falling back to this one.
--
-- Same shape as bl.rpc_host, and for the same reasons: a transfer is a
-- long sequence of socket and filesystem work that has no business
-- competing with the console and the launcher's tick, and a service in
-- its own VM survives a wedged main thread.
--
-- What is different is the lock. Main writes the log and the stage
-- records; the worker writes uploads. Two concurrent writers crash this
-- port's PhysFS - measured, main died on its 1st iteration and the worker
-- on its 13th - so starting this worker REQUIRES a working two-party
-- lock, and main must put its own writes behind the same one. A host that
-- cannot establish that is refused rather than started, because an
-- unsynchronised second writer is worse than no worker at all.
local worker_host = require("bl.worker_host")

local M = {}

M.CTL_CHANNEL = "bl_ftp_ctl"
M.STATUS_CHANNEL = "bl_ftp_status"
M.WORKER_PROGRAM = "bl/ftp_worker.lua"

function M.start_worker(deps)
    local ffi, info = deps.ffi, deps.info
    local worker, sync = deps.worker, deps.sync

    local hz, hz_why = worker.measure_hz(ffi, deps.call, info.sdk_base,
                                         deps.clock, 0.25)
    if not hz then return nil, "timer calibration: " .. tostring(hz_why) end

    -- The ordering primitives are not optional here: they ARE the lock.
    local bound, sync_why = sync.bind(ffi, deps.call_api, info)
    if not bound then return nil, "sync primitives: " .. tostring(sync_why) end

    local lockmod = deps.lock
    local ok_region, region = pcall(deps.shm.create, ffi,
                                    lockmod.SIZE + 64, "ftp-fs-lock")
    if not (ok_region and type(region) == "table") then
        return nil, "lock region: " .. tostring(region)
    end
    local main_lock = lockmod.new(ffi, region, lockmod.PARTY_MAIN,
                                  {barrier = bound.barrier})
    -- Exactly one party initialises, before the other thread exists:
    -- zeroing later would release a lock the worker still holds.
    main_lock:reset()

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
            {"passive_port", deps.passive_port},
            {"ip", deps.ip},
            {"build_id", deps.build_id},
            {"timer_hz", hz},
            {"barrier_offset", bound.barrier_offset},
            {"lock_address", region.address},
            {"lock_timeout", deps.lock_timeout},
        }})
    if not host then return nil, why, lines end

    host.kind = "worker"
    host.port, host.passive_port = deps.port, deps.passive_port
    host.timer_hz = hz
    -- Main's end of the same lock. The caller must put its own filesystem
    -- writes behind this, or the worker is the second unsynchronised
    -- writer that was being avoided.
    host.lock = main_lock
    host.lock_region = region
    return host
end

M.drain_status = worker_host.drain_status
M.stop = worker_host.stop

-- How many sessions the worker believes are open, parsed from its event
-- lines. Main needs this for the relaunch gate, which refuses while a
-- transfer is in flight, and it cannot see the worker's sockets.
function M.note_event(host, line)
    local kind = line:match("^EV (%S+)")
    if not kind then return end
    if kind == "connect" then host.sessions = (host.sessions or 0) + 1
    elseif kind == "disconnect" then
        host.sessions = math.max(0, (host.sessions or 0) - 1)
    end
end

function M.sessions_open(host)
    return host and host.sessions or 0
end

return M
