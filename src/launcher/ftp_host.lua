-- Starting the FTP service in a worker thread, falling back to this one.
--
-- Same shape as launcher.rpc_host, and for the same reasons: a transfer is a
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
local worker_host = require("launcher.worker_host")

local M = {}

M.CTL_CHANNEL = "launcher_ftp_ctl"
M.STATUS_CHANNEL = "launcher_ftp_status"
M.WORKER_PROGRAM = "launcher/ftp_worker.lua"

---@param deps table love.thread as deps.thread, ffi, the native call pair
---                  (call and call_api), resolved image info, the worker,
---                  sync, shared_memory and lock modules, a clock, and the
---                  service's ports, ip, build_id and lock timeout
---@return table? host worker host as launcher.worker_host.start built it,
---                    with main's end of the filesystem lock attached
---@return string? reason why the worker could not be started
---@return string[]? lines status lines the worker emitted before failing
function M.start_worker(deps)
    local ffi, info = deps.ffi, deps.info
    local worker, sync = deps.worker, deps.sync

    local hz, hz_why = worker.measure_hz(ffi, deps.call, info.sdk_base,
                                         deps.clock, 0.25, info)
    if not hz then return nil, "timer calibration: " .. tostring(hz_why) end

    -- The ordering primitives are not optional here: they ARE the lock.
    local bound, sync_why = sync.bind(ffi, deps.call_api, info)
    if not bound then return nil, "sync primitives: " .. tostring(sync_why) end

    local lockmod = deps.lock
    local ok_region, region = pcall(deps.shared_memory.create, ffi,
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
        -- These pairs are what the worker reads back off the control
        -- channel before "go": they become launcher.ftp_worker.config,
        -- which launcher/ftp_worker.lua declares.
        config = {
            {"sdk_base", info.sdk_base},
            {"off", "return {" .. table.concat(offsets, ",") .. "}"},
            {"signatures", worker.serialize_signatures(info.signatures)},
            {"sleep_bytes", info.signatures and info.signatures.thread_sleep
                and info.signatures.thread_sleep[1] or worker.SLEEP.bytes},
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

return M
