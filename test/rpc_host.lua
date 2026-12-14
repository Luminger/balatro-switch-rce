-- launcher.rpc_host: spawning the worker that serves RPC.
--
-- The failure paths matter more than the happy one here. RPC runs only in
-- a worker; a worker that cannot start is a reported network error the
-- caller retries, never a main-thread server. Per-request RPC activity
-- must also never touch the save - an append is an fsp-srv request in the
-- heap a campaign measures - which this file pins as an invariant below.
---@param T table|{check: fun(string, any, any?): nil}
---@param H table
---@return nil
return function(T, H)
    local rpc_host = require("launcher.rpc_host")

    ---@return table
    local function channel()
        local q = {}
        return {
            ---@param _ table
            ---@param v any
            ---@return nil
            push = function(_, v) q[#q+1] = v end,
            ---@return any?
            pop = function() return table.remove(q, 1) end,
            ---@return any?
            peek = function() return q[1] end,
            queue = q}
    end

    ---@param over table?
    ---@return table, table, table
    local function rig(over)
        -- Forward-declared: the wait callback below closes over it, and a
        -- local is not in scope inside its own initialiser.
        local deps
        local channels = {}
        local started = {}
        local now = 0
        deps = {
            thread = {
                ---@param name string
                ---@return table
                getChannel = function(name)
                    channels[name] = channels[name] or channel()
                    return channels[name]
                end,
                ---@param program string
                ---@return table
                newThread = function(program)
                    started.program = program
                    return {
                        ---@return nil
                        start = function() started.ran = true end}
                end,
            },
            worker = {
                ---@return number
                measure_hz = function() return 31250000 end},
            sync = {
                ---@return table
                bind = function()
                    return {
                        ---@return nil
                        barrier = function() end,
                        ---@return nil
                        wake = function() end,
                        -- The worker can only speak AFTER it is spawned: start_worker
                        -- clears stale channel contents first, so anything pushed
                        -- before the spawn is correctly discarded.
                        ---@return nil
                        wait = function() if deps.on_wait then deps.on_wait() end end,
                        barrier_offset = 0x132664}
                end},
            shared_memory = {
                ---@param _ table
                ---@param size integer
                ---@return table
                create = function(_, size) return {address = 4096, size = size} end},
            cross_thread = {OVERHEAD = 256,
                       ---@return nil
                       format = function() end,
                       ---@return table
                       producer = function() return {kind = "tx"} end,
                       ---@return table
                       consumer = function() return {kind = "rx"} end},
            ffi = {}, info = {sdk_base = 0x400,
                              off = {a = 1, b = 2, system_tick = 0x12fc00,
                                     thread_sleep = 0x12fd90,barrier = 0x132664},
                              version = "1.0.1o-FULL"},
            ---@return nil
            call = function() end, call_api = {
                ---@return nil
                declare = function() end},
            ---@return number
            clock = function() now = now + 0.01 return now end,
            -- The worker can only speak AFTER it is spawned: start_worker
            -- clears stale channel contents first, so anything pushed
            -- before the spawn is correctly discarded.
            ---@return nil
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
        ---@return nil
        deps.on_wait = function()
            deps.thread.getChannel(rpc_host.STATUS_CHANNEL):push("READY")
        end
        local host, why = rpc_host.start_worker(deps)
        T.check("the worker starts and reports ready", host ~= nil, why)
        T.check("it runs the worker program from the save",
                started.program == "launcher/rpc_worker.lua" and started.ran == true)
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
        local selected = assert(loadstring(cfg.off))()
        T.check("the worker receives the selected timer and sleep RVAs",
                selected.system_tick == 0x12fc00 and selected.thread_sleep == 0x12fd90)
        T.check("worker config carries no per-gadget byte signatures",
                cfg.signatures == nil and cfg.sleep_bytes == nil)
        T.check("the worker is told the ring addresses and size",
                cfg.eval_request ~= nil and cfg.eval_reply ~= nil
                and cfg.ring_capacity == rpc_host.RING_CAPACITY)
        T.check("the worker is told the measured frequency",
                cfg.timer_hz == 31250000)
        T.check("the worker is told where to listen",
                cfg.port == 9026 and cfg.ip == "10.0.0.5")
        T.check("the worker inherits the barrier from the selected profile",
                selected.barrier == 0x132664 and cfg.barrier_offset == nil)
    end

    -- A READY left over from a previous worker must not be mistaken for
    -- this one's: the channel is cleared before the new worker is told
    -- anything at all.
    T.check("a stale READY from a previous run is not accepted",
            ---@return boolean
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
            ---@return boolean
            (function()
                local host, why = rpc_host.start_worker(rig({
                    worker = {
                        ---@return nil, string
                        measure_hz = function() return nil, "gadget mismatch" end}}))
                return host == nil and tostring(why):find("calibration", 1, true) ~= nil
            end)())

    T.check("missing sync primitives stop the worker starting",
            ---@return boolean
            (function()
                local host, why = rpc_host.start_worker(rig({
                    sync = {
                        ---@return nil, string
                        bind = function() return nil, "no gadget" end}}))
                return host == nil and tostring(why):find("sync", 1, true) ~= nil
            end)())

    T.check("a thread that will not spawn is reported",
            ---@return boolean
            (function()
                local deps = rig()
                ---@return nil
                deps.thread.newThread = function() error("spawn refused") end
                local host, why = rpc_host.start_worker(deps)
                return host == nil and tostring(why):find("newThread", 1, true) ~= nil
            end)())

    T.check("a worker that never reports ready times out",
            ---@return boolean
            (function()
                local host, why = rpc_host.start_worker(rig())
                return host == nil and tostring(why):find("READY", 1, true) ~= nil
            end)())

    T.check("a worker that reports FATAL does not become a host",
            ---@return boolean
            (function()
                local deps = rig()
                ---@return nil
                deps.on_wait = function()
                    deps.thread.getChannel(rpc_host.STATUS_CHANNEL)
                        :push("FATAL listener: EADDRINUSE")
                end
                local host, why = rpc_host.start_worker(deps)
                return host == nil and tostring(why):find("EADDRINUSE", 1, true) ~= nil
            end)())

    T.check("a non-numeric offset is refused before spawning a thread",
            ---@return boolean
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
        ---@return nil
        deps.on_wait = function()
            deps.thread.getChannel(rpc_host.STATUS_CHANNEL):push("READY")
        end
        rpc_host.start_worker(deps)
        T.check("a dirty control channel is cleared before configuring",
                channels[rpc_host.CTL_CHANNEL].queue[1] == "sdk_base")
    end

    -- Status drain: worker lines reach the console without a title-exit gate.
    do
        local status = channel()
        local host = {status = status}
        status:push("conn 1") status:push("conn 2")
        local lines = {}
        local n = rpc_host.drain_status(host,
            ---@param l string
            ---@return nil
            function(l) lines[#lines+1] = l end)
        T.check("status lines are drained for the log",
                n == 2 and lines[1] == "conn 1")
        T.check("an empty channel drains nothing",
                rpc_host.drain_status(host,
                    ---@return nil
                    function() end) == 0)

        status:push("STOPPED stopped")
        rpc_host.drain_status(host,
            ---@return nil
            function() end)
        T.check("a stopped worker is noticed", host.stopped == true)

        local flood = channel()
        for i = 1, 100 do flood:push("line " .. i) end
        T.check("draining is bounded: this runs on the thread that draws",
                rpc_host.drain_status({status = flood},
                    ---@return nil
                    function() end, 8) == 8)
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
        local ftp_host = require("launcher.ftp_host")
        local lockmod = require("launcher.lock")
        local ffi = require("ffi")

        ---@param over table?
        ---@return table
        local function ftp_rig(over)
            local deps = rig()
            deps.worker = {
                ---@return number
                measure_hz = function() return 31250000 end}
            deps.lock = lockmod
            deps.shared_memory = {
                ---@param _ table
                ---@param size integer
                ---@return table
                create = function(_, size)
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
        ---@return nil
        deps.on_wait = function()
            deps.thread.getChannel(ftp_host.STATUS_CHANNEL):push("READY")
        end
        local host, why = ftp_host.start_worker(deps)
        T.check("the ftp worker starts and reports ready", host ~= nil, why)
        T.check("it runs the ftp worker program",
                host and host.program == "launcher/ftp_worker.lua")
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
        local ftp_offsets = assert(loadstring(cfg.off))()
        T.check("ftp worker receives only selected profile RVAs",
                ftp_offsets.system_tick == 0x12fc00
                and ftp_offsets.thread_sleep == 0x12fd90
                and cfg.signatures == nil and cfg.sleep_bytes == nil)

        -- Without ordering primitives there is no lock, and without a lock
        -- a second writer is the crash. Refuse rather than start.
        local nosync = ftp_rig({sync = {
            ---@return nil, string
            bind = function()
                return nil, "no barrier gadget" end}})
        local h2, why2 = ftp_host.start_worker(nosync)
        T.check("no sync primitives means no ftp worker at all",
                h2 == nil and tostring(why2):find("sync", 1, true) ~= nil)

        local nohz = ftp_rig({worker = {
            ---@return nil, string
            measure_hz = function()
                return nil, "gadget mismatch" end}})
        T.check("an uncalibrated timer stops the ftp worker starting",
                ftp_host.start_worker(nohz) == nil)

    end

    -- ------------------------------------------- retiring a worker
    -- Stopping a worker is a request, not an act: it does not see it
    -- until its loop comes round. Rebinding before it has released its
    -- listener means the new worker cannot bind, which on a rebind would
    -- silently cost the very service being restored.
    do
        local worker_host = require("launcher.worker_host")
        ---@return table
        local function channel()
            local q = {}
            return {
                ---@param _ table
                ---@param v any
                ---@return nil
                push = function(_, v) q[#q+1] = v end,
                ---@return any?
                pop = function() return table.remove(q, 1) end,
                ---@return any?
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
                worker_host.stopped(host,
                    ---@param l string
                    ---@return nil
                    function(l) seen[#seen+1] = l end) == false)
        T.check("its lines still reach the caller", seen[1] == "conn 3")

        status:push("STOPPED network resume")
        T.check("it is gone once it says STOPPED",
                worker_host.stopped(host) == true)
        T.check("and stays gone", worker_host.stopped(host) == true)

        -- A STOPPED line is the worker's last word, not proof that its
        -- native thread has finished leaving. The engine's thread
        -- trampoline uses the thread object AFTER the body returns - it
        -- takes a mutex inside that object to record that it is no longer
        -- running - so dropping the last reference in that window frees
        -- memory the exiting thread is about to use. The heap reuses it at
        -- once, and the exiting thread branches through whatever landed
        -- there: faults at address 0, and at addresses that are readable
        -- ASCII fragments of Lua strings.
        local live = {status = channel(), ctl = channel(),
                      thread = {
                          ---@return boolean
                          isRunning = function() return true end}}
        T.check("a thread still inside the engine is reported running",
                worker_host.running(live) == true)
        local gone = {status = channel(), ctl = channel(),
                      thread = {
                          ---@return boolean
                          isRunning = function() return false end}}
        T.check("and one that has left is not",
                worker_host.running(gone) == false)
        -- A build that cannot answer must not read as "gone": that is the
        -- answer that frees the object.
        T.check("a build without the question answers nil, not false",
                worker_host.running({status = channel(), thread = {}}) == nil)
        T.check("no thread at all is not running",
                worker_host.running({status = channel()}) == false)

        -- The anchor. A started thread stays held by this module for the
        -- life of the process, whatever the caller does with its host
        -- table - callers drop those on stop, and staging a new worker
        -- replaces one while the old thread is still alive.
        local held_before = worker_host.anchored()
        local started = worker_host.start(
            {thread = love.thread,
             ---@return number
             clock = function() return 0 end,
             ready_timeout = 0},
            {ctl = "anchor_ctl", status = "anchor_status",
             program = "return nil", config = {}})
        T.check("a start with no READY still returns no host", started == nil)
        T.check("but the thread it created is held anyway",
                worker_host.anchored() == held_before + 1)

        -- A worker that died is also gone; waiting for a STOPPED that can
        -- never arrive would strand the service for the whole deadline.
        local dead = {status = channel(), ctl = channel()}
        dead.status:push("FATAL listener: EADDRINUSE")
        T.check("a worker that died counts as gone",
                worker_host.stopped(dead) == true)

        T.check("a host that never existed is trivially gone",
                worker_host.stopped(nil) == true)
    end

    -- Per-request RPC chatter reaches neither the save nor the screen. The
    -- RPC engine never logs or writes a file, and the worker constructs its
    -- server with no per-request event sink, so there is nothing to append
    -- as requests arrive. Pinned as source invariants so a future edit
    -- cannot quietly reintroduce the heap noise the worker exists to avoid.
    do
        ---@param path string
        ---@return string
        local function slurp(path) local f = assert(io.open(path)); local s = f:read("*a"); f:close(); return s end
        local rpc = slurp("src/lua/launcher/rpc.lua")
        -- Named as a require, not as a mention: the engine serves the log to
        -- followers and says so in its comments, but it must not be able to
        -- WRITE one. It takes the lines through an injected log_source and
        -- loads no logging module of its own.
        T.check("the RPC engine never writes the save or logs per request",
                not rpc:find('require%("launcher%.log') and not rpc:find("%.append%(")
                and not rpc:find("%.write%(") and not rpc:find("filesystem"))
        T.check("and reads the log only through what it was given",
                rpc:find("self%.log_source") ~= nil)
        local worker = slurp("src/lua/launcher/rpc_worker.lua")
        T.check("the RPC worker server is built with no per-request event sink",
                not worker:find("on_event") and not worker:find("on_stage"))
    end
end
