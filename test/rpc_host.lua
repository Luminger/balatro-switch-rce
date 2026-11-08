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

    -- --------------------------------------------------- the FTP host
    -- Same shape, but it brings a SECOND filesystem writer into being,
    -- and two concurrent writers crash this port. So it must refuse to
    -- start unless the lock could be established.
    do
        local ftp_host = require("bl.ftp_host")
        local lockmod = require("bl.lock")
        local ffi = require("ffi")

        local function ftp_rig(over)
            local deps = rig()
            deps.worker = {measure_hz = function() return 31250000 end}
            deps.lock = lockmod
            deps.shm = {create = function(_, size)
                local buf = ffi.new("uint8_t[?]", size + 64)
                local raw = tonumber(ffi.cast("uintptr_t", buf))
                local base = raw + ((64 - raw % 64) % 64)
                return {address = base, size = size, buf = buf}
            end}
            -- A real ffi: the lock is built over actual memory here, so
            -- its loads and stores are genuinely exercised.
            deps.ffi = ffi
            deps.port, deps.passive_port = 5000, 5001
            for k, v in pairs(over or {}) do deps[k] = v end
            return deps
        end

        local deps = ftp_rig()
        deps.on_wait = function()
            deps.thread.getChannel(ftp_host.STATUS_CHANNEL):push("READY")
        end
        local host, why = ftp_host.start_worker(deps)
        T.check("the ftp worker starts and reports ready", host ~= nil, why)
        T.check("it runs the ftp worker program",
                host and host.program == "bl/ftp_worker.lua")
        T.check("both ports are carried",
                host.port == 5000 and host.passive_port == 5001)
        T.check("main gets its end of the shared lock",
                host.lock ~= nil and host.lock.party == lockmod.PARTY_MAIN)

        local ctl = deps.thread.getChannel(ftp_host.CTL_CHANNEL)
        local cfg = {}
        local q = {}
        -- read back what was pushed
        local v = ctl:pop()
        while v ~= nil do q[#q+1] = v v = ctl:pop() end
        for i = 1, #q - 1, 2 do cfg[q[i]] = q[i+1] end
        T.check("the worker is told where the lock lives",
                cfg.lock_address ~= nil)
        T.check("the worker is told both ports",
                cfg.port == 5000 and cfg.passive_port == 5001)

        -- Without ordering primitives there is no lock, and without a lock
        -- a second writer is the crash. Refuse rather than start.
        local nosync = ftp_rig({sync = {bind = function()
            return nil, "no barrier gadget" end}})
        local h2, why2 = ftp_host.start_worker(nosync)
        T.check("no sync primitives means no ftp worker at all",
                h2 == nil and tostring(why2):find("sync", 1, true) ~= nil)

        local nohz = ftp_rig({worker = {measure_hz = function()
            return nil, "gadget mismatch" end}})
        T.check("an uncalibrated timer stops the ftp worker starting",
                ftp_host.start_worker(nohz) == nil)

        -- Session counting: main cannot see the worker's sockets, and the
        -- relaunch gate refuses while a transfer is in flight.
        local h3 = {}
        T.check("a fresh host reports no sessions",
                ftp_host.sessions_open(h3) == 0)
        ftp_host.note_event(h3, "EV connect 10.0.0.9:5555 fd=3 1/4")
        ftp_host.note_event(h3, "EV connect 10.0.0.9:5556 fd=4 2/4")
        T.check("connects are counted", ftp_host.sessions_open(h3) == 2)
        ftp_host.note_event(h3, "EV disconnect 10.0.0.9:5555 fd=3 QUIT")
        T.check("disconnects are counted", ftp_host.sessions_open(h3) == 1)
        ftp_host.note_event(h3, "EV command 10.0.0.9:5556 LIST")
        T.check("other events do not move the count",
                ftp_host.sessions_open(h3) == 1)
        ftp_host.note_event(h3, "EV disconnect 10.0.0.9:5556 fd=4 QUIT")
        ftp_host.note_event(h3, "EV disconnect stray")
        T.check("the count cannot go negative",
                ftp_host.sessions_open(h3) == 0)
        ftp_host.note_event(h3, "not an event line")
        T.check("a non-event line is ignored", ftp_host.sessions_open(h3) == 0)
    end

    -- ------------------------------------------- retiring a worker
    -- Stopping a worker is a request, not an act: it does not see it
    -- until its loop comes round. Rebinding before it has released its
    -- listener means the new worker cannot bind, which on a rebind would
    -- silently cost the very service being restored.
    do
        local worker_host = require("bl.worker_host")
        local function channel()
            local q = {}
            return {push = function(_, v) q[#q+1] = v end,
                    pop = function() return table.remove(q, 1) end,
                    peek = function() return q[1] end, queue = q}
        end

        local status = channel()
        local host = {status = status, ctl = channel()}
        worker_host.stop(host, "network resume")
        T.check("stopping asks the worker to go",
                host.ctl.queue[1] == "stop" and host.stopping == "network resume")
        T.check("a worker that has said nothing is not yet gone",
                worker_host.stopped(host) == false)

        status:push("conn 3")
        local seen = {}
        T.check("still not gone while it is only chattering",
                worker_host.stopped(host, function(l) seen[#seen+1] = l end) == false)
        T.check("its lines still reach the caller", seen[1] == "conn 3")

        status:push("STOPPED network resume")
        T.check("it is gone once it says STOPPED",
                worker_host.stopped(host) == true)
        T.check("and stays gone", worker_host.stopped(host) == true)

        -- A worker that died is also gone; waiting for a STOPPED that can
        -- never arrive would strand the service for the whole deadline.
        local dead = {status = channel(), ctl = channel()}
        dead.status:push("FATAL listener: EADDRINUSE")
        T.check("a worker that died counts as gone",
                worker_host.stopped(dead) == true)

        T.check("a host that never existed is trivially gone",
                worker_host.stopped(nil) == true)
    end

end
