-- bl.rpc_host: choosing between a worker-hosted and an in-process RPC.
--
-- The failure paths matter more than the happy one here. A worker that
-- cannot start must degrade to an in-process server rather than leaving
-- the console unreachable: "no RPC and no FTP" is the one state this
-- project cannot recover from over the network.
return function(T, H)
    local rpc_host = require("bl.rpc_host")

    local function channel()
        local q = {}
        return {push = function(_, v) q[#q+1] = v end,
                pop = function() return table.remove(q, 1) end,
                peek = function() return q[1] end,
                queue = q}
    end

    local function rig(over)
        -- Forward-declared: the wait callback below closes over it, and a
        -- local is not in scope inside its own initialiser.
        local deps
        local channels = {}
        local started = {}
        local now = 0
        deps = {
            thread = {
                getChannel = function(name)
                    channels[name] = channels[name] or channel()
                    return channels[name]
                end,
                newThread = function(program)
                    started.program = program
                    return {start = function() started.ran = true end}
                end,
            },
            worker = {measure_hz = function() return 31250000 end},
            sync = {bind = function()
                return {barrier = function() end, wake = function() end,
                        -- The worker can only speak AFTER it is spawned: start_worker
            -- clears stale channel contents first, so anything pushed
            -- before the spawn is correctly discarded.
            wait = function() if deps.on_wait then deps.on_wait() end end, barrier_offset = 0x132664}
            end},
            shm = {create = function(_, size) return {address = 4096, size = size} end},
            xthread = {OVERHEAD = 256,
                       format = function() end,
                       producer = function() return {kind = "tx"} end,
                       consumer = function() return {kind = "rx"} end},
            ffi = {}, info = {sdk_base = 0x400, off = {a = 1, b = 2},
                              version = "1.0.1o-FULL"},
            call = function() end, call_api = {declare = function() end},
            clock = function() now = now + 0.01 return now end,
            -- The worker can only speak AFTER it is spawned: start_worker
            -- clears stale channel contents first, so anything pushed
            -- before the spawn is correctly discarded.
            wait = function() if deps.on_wait then deps.on_wait() end end,
            port = 9026, ip = "10.0.0.5", build_id = "testbuild",
            ready_timeout = 1,
        }
        for k, v in pairs(over or {}) do deps[k] = v end
        return deps, channels, started
    end

    -- The happy path: config crosses, the thread runs the right program,
    -- and READY is awaited rather than assumed.
    do
        local deps, channels, started = rig()
        deps.on_wait = function()
            deps.thread.getChannel(rpc_host.STATUS_CHANNEL):push("READY")
        end
        local host, why = rpc_host.start_worker(deps)
        T.check("the worker starts and reports ready", host ~= nil, why)
        T.check("it runs the worker program from the save",
                started.program == "bl/rpc_worker.lua" and started.ran == true)
        T.check("the host knows it is worker-hosted and on which port",
                host.kind == "worker" and host.port == 9026)
        T.check("the measured timer frequency is carried, not assumed",
                host.timer_hz == 31250000)

        -- Config is a flat key/value sequence ending in "go", because this
        -- port's Thread:start() forwards no varargs.
        local ctl = channels[rpc_host.CTL_CHANNEL].queue
        local cfg = {}
        for i = 1, #ctl - 1, 2 do cfg[ctl[i]] = ctl[i+1] end
        T.check("config terminates with go", ctl[#ctl] == "go")
        T.check("the worker is told where the image is",
                cfg.sdk_base == 0x400 and cfg.off:find("%[\"a\"%]=1"))
        T.check("the worker is told the ring addresses and size",
                cfg.eval_request ~= nil and cfg.eval_reply ~= nil
                and cfg.ring_capacity == rpc_host.RING_CAPACITY)
        T.check("the worker is told the measured frequency",
                cfg.timer_hz == 31250000)
        T.check("the worker is told where to listen",
                cfg.port == 9026 and cfg.ip == "10.0.0.5")
        T.check("the barrier offset is reused, not rescanned per thread",
                cfg.barrier_offset == 0x132664)
    end

    -- A READY left over from a previous worker must not be mistaken for
    -- this one's: the channel is cleared before the new worker is told
    -- anything at all.
    T.check("a stale READY from a previous run is not accepted",
            (function()
                local deps = rig()
                deps.thread.getChannel(rpc_host.STATUS_CHANNEL):push("READY")
                return rpc_host.start_worker(deps) == nil
            end)())

    -- Every failure must be RETURNED, since the caller falls back on nil.
    do
        local host, why = rpc_host.start_worker(rig({thread = {}}))
        T.check("a build without love.thread is reported, not raised",
                host == nil and tostring(why):find("love.thread", 1, true))
    end

    T.check("a timer that cannot be calibrated stops the worker starting",
            (function()
                local host, why = rpc_host.start_worker(rig({
                    worker = {measure_hz = function() return nil, "gadget mismatch" end}}))
                return host == nil and tostring(why):find("calibration", 1, true) ~= nil
            end)())

    T.check("missing sync primitives stop the worker starting",
            (function()
                local host, why = rpc_host.start_worker(rig({
                    sync = {bind = function() return nil, "no gadget" end}}))
                return host == nil and tostring(why):find("sync", 1, true) ~= nil
            end)())

    T.check("a thread that will not spawn is reported",
            (function()
                local deps = rig()
                deps.thread.newThread = function() error("spawn refused") end
                local host, why = rpc_host.start_worker(deps)
                return host == nil and tostring(why):find("newThread", 1, true) ~= nil
            end)())

    T.check("a worker that never reports ready times out",
            (function()
                local host, why = rpc_host.start_worker(rig())
                return host == nil and tostring(why):find("READY", 1, true) ~= nil
            end)())

    T.check("a worker that reports FATAL does not become a host",
            (function()
                local deps = rig()
                deps.on_wait = function()
                    deps.thread.getChannel(rpc_host.STATUS_CHANNEL)
                        :push("FATAL listener: EADDRINUSE")
                end
                local host, why = rpc_host.start_worker(deps)
                return host == nil and tostring(why):find("EADDRINUSE", 1, true) ~= nil
            end)())

    T.check("a non-numeric offset is refused before spawning a thread",
            (function()
                local deps, _, started = rig()
                deps.info.off.bad = "nonsense"
                local host = rpc_host.start_worker(deps)
                return host == nil and started.ran == nil
            end)())

    -- Stale channel contents from a previous run must not be read as this
    -- run's configuration.
    do
        local deps, channels = rig()
        local ctl = deps.thread.getChannel(rpc_host.CTL_CHANNEL)
        ctl:push("leftover") ctl:push("junk")
        deps.on_wait = function()
            deps.thread.getChannel(rpc_host.STATUS_CHANNEL):push("READY")
        end
        rpc_host.start_worker(deps)
        T.check("a dirty control channel is cleared before configuring",
                channels[rpc_host.CTL_CHANNEL].queue[1] == "sdk_base")
    end

    -- Status drain: how worker lines reach the console and how the
    -- relaunch acknowledgement gets back to the thread that relaunches.
    do
        local status = channel()
        local host = {status = status}
        status:push("conn 1") status:push("conn 2")
        local lines = {}
        local n = rpc_host.drain_status(host, function(l) lines[#lines+1] = l end)
        T.check("status lines are drained for the log",
                n == 2 and lines[1] == "conn 1")
        T.check("an empty channel drains nothing",
                rpc_host.drain_status(host, function() end) == 0)

        status:push("RELAUNCH-ACK")
        rpc_host.drain_status(host, function() end)
        T.check("the relaunch acknowledgement crosses back from the worker",
                host.relaunch_ack == true)

        status:push("STOPPED stopped")
        rpc_host.drain_status(host, function() end)
        T.check("a stopped worker is noticed", host.stopped == true)

        local flood = channel()
        for i = 1, 100 do flood:push("line " .. i) end
        T.check("draining is bounded: this runs on the thread that draws",
                rpc_host.drain_status({status = flood}, function() end, 8) == 8)
    end

    -- Arming is what makes the acknowledgement specific to THIS relaunch.
    do
        local ctl = channel()
        local host = {ctl = ctl, relaunch_ack = true}
        T.check("arming asks the worker to report its next reply",
                rpc_host.arm_relaunch(host) and ctl.queue[1] == "relaunch_arm")
        T.check("arming clears any stale acknowledgement",
                host.relaunch_ack == false)
        T.check("arming a host with no control channel fails honestly",
                rpc_host.arm_relaunch({}) == false)
    end

    do
        local ctl = channel()
        local host = {ctl = ctl}
        rpc_host.stop(host, "network resume")
        T.check("stopping asks the worker to release its listener",
                ctl.queue[1] == "stop" and host.stopping == "network resume")
        T.check("stopping nothing is safe", pcall(rpc_host.stop, nil))
    end
end
