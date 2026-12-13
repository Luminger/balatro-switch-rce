-- The launcher's network state machine, worker-only.
--
-- Both RPC and FTP run exclusively in their own worker VMs; there is no
-- main-thread server and no fallback. This drives app.lua with injected
-- worker hosts so the state machine - first paint, identification, worker
-- startup, focus/sleep/IP rebind, and reconnect after a stopped worker -
-- is exercised without real threads.
---@param T table test runner
---@param H table harness
---@return nil
return function(T, H)
    local check = T.check

    local info = {sdk_base = 0x10000000,
                  off = require("launcher.offsets").by_id("balatro-1.0.1f").sdk}

    -- Counters the fake hosts report through.
    local rpc = {started = 0, stopped = 0}
    local ftp = {started = 0, stopped = 0}
    local sockets = 0
    local current_ip = "192.168.131.151"

    ---@param side table the per-service counter table
    ---@param tag string "RPC" or "FTP"
    ---@return table host a synthetic worker host
    local function make_host(side, tag, deps)
        side.started = side.started + 1
        side.deps = deps
        return {kind = "worker", tag = tag, stopped = false,
                timer_hz = 31250000, requests = {}, replies = {},
                lock = {party = "main"}, status = {}, ctl = {}}
    end

    ---@return nil
    local function install_fakes()
        -- Socket layer: initializes and reports an IP, binds nothing.
        package.loaded["launcher.socket"] = {
            ---@return table socket
            new = function()
                sockets = sockets + 1
                return {ip = current_ip,
                    ---@param self table
                    ---@return boolean? ready
                    ---@return string? reason
                    initialize = function(self) return self:refresh_ip() end,
                    ---@param self table
                    ---@return boolean? ready
                    ---@return string? reason
                    refresh_ip = function(self)
                        self.ip = current_ip
                        if not current_ip then return nil, "pending: no IP" end
                        return true
                    end,
                    ---@return table transport
                    transport = function() return {} end}
            end}
        package.loaded["launcher.resolve"] = {
            ---@return string version
            version = function() return "1.0.1f-FULL" end,
            ---@return table info
            resolve = function() return info end}
        -- Worker hosts: each start_worker yields a synthetic host. stop()
        -- marks it, and a parked host confirms its own shutdown at once.
        package.loaded["launcher.rpc_host"] = {
            CTL_CHANNEL = "rpc_ctl", STATUS_CHANNEL = "rpc_status",
            ---@return table host
            ---@param deps table what app.lua hands the worker host
            start_worker = function(deps) return make_host(rpc, "RPC", deps) end,
            ---@param host table
            ---@return nil
            stop = function(host) rpc.stopped = rpc.stopped + 1; host.stopped = true end,
            ---@return integer drained
            drain_status = function() return 0 end}
        package.loaded["launcher.ftp_host"] = {
            CTL_CHANNEL = "ftp_ctl", STATUS_CHANNEL = "ftp_status",
            ---@return table host
            ---@param deps table what app.lua hands the worker host
            start_worker = function(deps) return make_host(ftp, "FTP", deps) end,
            ---@param host table
            ---@return nil
            stop = function(host) ftp.stopped = ftp.stopped + 1; host.stopped = true end,
            ---@return integer drained
            drain_status = function() return 0 end}
        package.loaded["launcher.worker_host"] = {
            ---@param host table
            ---@param sink fun(line: string): nil
            ---@return boolean confirmed
            stopped = function(host, sink) return host.stopped == true end}
        -- The main-side eval forwarder and the filesystem lock wrapper are
        -- not under test here; make them inert.
        package.loaded["launcher.eval_bridge"] = {
            ---@return integer served
            serve = function() return 0 end}
        package.loaded["launcher.locked_filesystem"] = {
            ---@param fs table
            ---@return table wrapped
            wrap = function(fs) return fs end}
        -- The durable-stage committer walks the real mount table off the
        -- resolved sdk_base; this test boots the app against a stub base, so
        -- stub the walk (a console with the table not yet up behaves the
        -- same: the commit is deferred, never fatal).
        -- The wall clock is a native read off the resolved sdk_base too.
        -- H.wall is what the SDK would answer; nil is "not initialised".
        package.loaded["launcher.wallclock"] = {
            ---@return fun(): number?, string? reader
            bind = function()
                ---@return number? seconds
                ---@return string? reason
                return function()
                    if H.wall then return H.wall end
                    return nil, "the title has not initialised nn::time"
                end
            end}
        package.loaded["launcher.save_commit"] = {
            ---@return nil
            ---@return string reason
            find_save_accessor = function() return nil, "no mount table in this test" end}
        -- love.thread must look available so the worker path is taken.
        love.thread = love.thread or {
            ---@return table thread
            newThread = function() return {start = function() end} end,
            ---@return table channel
            getChannel = function() return {push = function() end,
                                            pop = function() return nil end,
                                            clear = function() end} end}
        -- The native bridge is part of every supported image; mark it ready
        -- so a host test does not try a real call.
        require("launcher.native_call").ready = true
    end

    ---@param n integer
    ---@return nil
    local function frames(n)
        for _ = 1, n do pcall(love.update, 1/60); pcall(love.draw) end
    end

    H.files["conf.lua"], H.files["main.lua"] = "return 1", "return 2"
    H.files["launcher/app.lua"] = "return 3"
    install_fakes()
    -- What the SDK's clock answers: 2026-12-13 18:50:57 UTC.
    H.wall = 1797187857
    local app = require("launcher.app").boot()
    ---@return nil
    function love.update() end
    ---@return nil
    function love.draw() end

    ---@return string row the status bar's top row, joined
    local function bar()
        local row, y = {}, H.printed[1] and H.printed[1].y
        for _, item in ipairs(H.printed) do
            if item.y == y then row[#row + 1] = item.text end
        end
        return table.concat(row, " ")
    end

    pcall(love.update, 1/60); pcall(love.draw)
    check("first screen paints before fingerprint or SDK setup",
          app.state == "first-frame" and rpc.started == 0
          and bar():find("BOOTING", 1, true) and not H.log():find("%[BOOT%]"))
    pcall(love.update, 1/60); pcall(love.draw)
    check("second frame draws build hashes before worker startup",
          app.state == "identifying" and rpc.started == 0
          and #require("launcher.log").manifest == 3)

    H.printed = {}
    pcall(love.update, 1/60); pcall(love.draw)
    check("third frame starts exactly one RPC and one FTP worker",
          app.state == "serving" and rpc.started == 1 and ftp.started == 1
          and sockets == 1)
    check("no listener is bound on the main thread",
          app.listeners ~= nil and #app.listeners == 0)
    check("both workers are held on the launcher table",
          app.rpc_worker ~= nil and app.ftp_worker ~= nil)

    -- The clock: read from the SDK once the bridge is up, shared with both
    -- workers, and behind Lua's own clock functions.
    do
        local log = require("launcher.log")
        check("boot dates the log from the SDK's wall clock",
              log.epoch() ~= nil
              and H.log():find("I [SYS] wall clock 2026-12-13 18:50:57 UTC", 1, true) ~= nil)
        check("lines captured before the wall clock was read are printed in wall time",
              ---@return boolean
              (function()
                  for _, line in ipairs(log.lines) do
                      if not line:match("^%d%d:%d%d:%d%d%.%d%d%d  ") then return false end
                  end
                  return #log.lines > 0
              end)())
        check("a missing module is an error here, not a search through libc",
              package.path == "" and package.cpath == ""
              and not pcall(require, "no.such.module"))
        check("the title cannot be quit from Lua once the launcher has booted",
              love.event.quit == nil)
        check("os.time() and os.clock() answer from the launcher's clock",
              os.time() == math.floor(assert(log.wall())) and os.clock() == log.uptime())
    end

    local row = bar()
    check("status bar shows brand, clock and both worker endpoints",
          row:find("LÖVE 2D // SWITCH RCE", 1, true)
          and row:find("RPC 192.168.131.151:9026", 1, true)
          and row:find("FTP 192.168.131.151:5000", 1, true)
          and row:match("%d%d:%d%d:%d%d")
          and not row:find("*", 1, true)
          and not row:find("LIVE", 1, true))
    check("no degraded main-thread marker is ever shown", not row:find("%*"))
    check("readiness keeps RPC and FTP in their own facilities",
          H.log():find("S [RPC] ready", 1, true)
          and H.log():find("S [FTP] ready", 1, true)
          and not H.log():find("from the main thread", 1, true))

    frames(2)
    check("workers are not restarted every frame",
          rpc.started == 1 and ftp.started == 1)
    local again = require("launcher.app").boot()
    check("conf/main re-entry is silent", again == app and app.loads == nil)

    -- Focus resume retires both workers and starts fresh ones.
    local now = 1.5
    ---@return number time
    love.timer.getTime = function() return now end
    love.focus(false); love.focus(true)
    frames(1)
    check("focus resume retires both workers and enters connecting",
          app.state == "connecting" and rpc.stopped == 1 and ftp.stopped == 1
          and #app.retiring == 2)
    -- Rebinding is two-phase: the retiring workers confirm their shutdown
    -- in one connecting frame, and the replacements start on the next.
    now = 1.7
    frames(2)
    check("focus resume restarts both workers without a title relaunch",
          app.state == "serving" and rpc.started == 2 and ftp.started == 2
          and sockets == 1)

    -- A time gap stands in for a sleep with no focus event.
    now = 12
    frames(1)
    check("time gap detects sleep without a focus event",
          app.state == "connecting" and rpc.stopped == 2)
    now = 12.3
    frames(2)
    check("wake gap restarts the workers",
          app.state == "serving" and rpc.started == 3 and sockets == 1)

    -- A sleep the timer did not count: the SDK's wall clock is suddenly a
    -- minute ahead of it. Noticed at the network poll, not every frame.
    H.wall = math.floor(assert(require("launcher.log").wall())) + 60
    now = 14.4
    frames(1)
    check("a wall clock that ran ahead of the timer is treated as a wake",
          app.state == "connecting" and rpc.stopped == 3)
    now = 14.7
    frames(2)
    check("the workers restart after a wall-clock wake, with the corrected time",
          app.state == "serving" and rpc.started == 4
          and require("launcher.log").timestamp():match("^%d%d:%d%d:%d%d%.%d%d%d$") ~= nil)
    H.wall = nil

    -- A roamed DHCP address rebinds.
    current_ip = "192.168.131.152"
    now = 16.8
    frames(1)
    check("roamed DHCP address change retires the workers",
          app.state == "connecting" and ftp.stopped == 4)
    now = 17
    frames(2)
    check("roamed IP is advertised after the workers restart",
          app.state == "serving" and app.net.ip == "192.168.131.152"
          and rpc.started == 5 and sockets == 1)

    -- A lost IP waits rather than advertising a stale address.
    current_ip = nil
    now = 19.2
    frames(1)
    check("lost Wi-Fi IP retires the workers",
          app.state == "connecting" and app.net.ip == nil)
    now = 19.4
    frames(2)
    check("reconnect waits without an IP",
          app.state == "connecting" and rpc.started == 5)
    current_ip = "192.168.131.153"
    now = 19.7
    frames(2)
    check("new IP recovers without a title relaunch",
          app.state == "serving" and app.net.ip == "192.168.131.153"
          and rpc.started == 6 and sockets == 1)

    -- A stopped worker triggers a reconnect rather than a silently dead
    -- endpoint. A fresh host reports stopped on its next service tick.
    now = 22.2
    app.rpc_worker.stopped = true
    frames(1)
    check("a stopped RPC worker does not leave a falsely advertised service",
          app.state == "connecting" and #app.retiring == 2)
    now = 22.5
    frames(3)
    check("a stopped RPC worker triggers a fresh startup",
          app.state == "serving" and rpc.started == 7)

    -- A worker that will not start is a reported network error, never a
    -- downgrade to a main-thread server.
    H.install(); H.reset_modules()
    install_fakes()
    rpc.started, ftp.started = 0, 0
    sockets = 0
    package.loaded["launcher.rpc_host"] = {
        CTL_CHANNEL = "rpc_ctl", STATUS_CHANNEL = "rpc_status",
        ---@return nil host
        ---@return string reason
        start_worker = function() return nil, "synthetic worker failure" end,
        ---@return nil
        stop = function() end,
        ---@return integer drained
        drain_status = function() return 0 end}
    local failed = require("launcher.app").boot()
    ---@return nil
    function love.update() end
    ---@return nil
    function love.draw() end
    frames(3)
    check("a worker that will not start is a network error, not a main-thread server",
          failed.state == "network-error" and failed.rpc_worker == nil
          and failed.ftp_worker == nil
          and H.log():find("synthetic worker failure", 1, true))

    -- Socket initialization failure is visible, not a false serving state.
    H.install(); H.reset_modules()
    install_fakes()
    package.loaded["launcher.socket"] = {
        ---@return table socket
        new = function() return {
            ---@return nil ready
            ---@return string reason
            initialize = function() return nil, "synthetic socket error" end} end}
    local broken = require("launcher.app").boot()
    ---@return nil
    function love.update() end
    ---@return nil
    function love.draw() end
    frames(3)
    check("setup errors are visible, not a false serving state",
          broken.state == "network-error"
          and H.log():find("synthetic socket error", 1, true))
end
