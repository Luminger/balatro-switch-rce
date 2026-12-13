-- Production launcher. The first frame paints the UI before fingerprinting
-- or entering nnSdk. Then native resolution and network setup run in the
-- main state; RPC/FTP use bounded nonblocking work on subsequent frames.
local log     = require("launcher.log")
local console = require("launcher.console")
local hooks   = require("launcher.hooks")
local resolve = require("launcher.resolve")
local call    = require("launcher.native")
local services= require("launcher.services")
local rpc_host= require("launcher.rpc_host")
local ftp_host= require("launcher.ftp_host")
local worker_host=require("launcher.worker_host")

-- The launcher table itself. It is published as the global __LAUNCHER, so
-- these field names are a contract with every payload, worker shim and
-- research chunk that reaches the launcher through it; the rest of the
-- table is this module's own bookkeeping.
---@class launcher.app
---@field state string first-frame/identifying/connecting/serving/network-error/ui-only
---@field info launcher.resolve.image? resolved image; nil while unidentified or unknown
---@field call love.ffi? the native-call surface, once native.install ran
---@field ffi table? the LuaJIT ffi module, once it loaded
---@field timer_hz number? counter rate measured here, for any state that needs it
---@field wallclock (fun(): number?, string?)? reads the SDK wall clock, once bound
-- The section is a launcher.awake.section; that class declares the data it
-- carries but not its enable/disable/on_resume methods, so the field stays
-- a table until it does.
---@field awake table? applet auto-sleep section, when one was bound
---@field console launcher.console
---@field log launcher.log
local M = {state="first-frame", log=log, console=console, hooks=hooks}
local REPL_PORT, FTP_PORT, PASV_PORT = 9026, 5000, 5001
local IP_CHECK_SECONDS = 2
-- A wall clock this far ahead of the monotonic timer means the console slept.
local WAKE_GAP_SECONDS = 8
-- How long to wait for a retiring worker to release its listener before
-- rebinding anyway. Long enough for a worker busy in a transfer to come
-- round its loop, short enough that a dead one does not strand the
-- service.
local RETIRE_SECONDS = 5
-- No "LIVE" label: when the services are up, the endpoints themselves say
-- so. Only pre-serving and failure states need naming.
local LABEL = {["first-frame"]="BOOTING", identifying="SCANNING",
               connecting="CONNECTING", ["network-error"]="ERROR",
               ["ui-only"]="UI ONLY"}

-- The status clock is an UPTIME counter, not a wall time. Nobody reading a
-- console needs the civil date in the corner, and uptime is a time this
-- launcher can always state. It is the same uptime every log line is
-- captured in; the lines print it as wall time once launcher.wallclock has
-- read the SDK's clock (see the TIME notes in launcher.log).

-- The clock is rendered separately, right-aligned by the console.
---@return string elapsed "UPTIME HH:MM:SS" since boot
function M.clock()
    local elapsed = math.floor(log.uptime() or 0)
    return ("UPTIME %02d:%02d:%02d"):format(
        math.floor(elapsed / 3600), math.floor(elapsed / 60) % 60, elapsed % 60)
end

-- Serving: each service is shown as the address a client actually types,
-- so the IP appears in front of every port rather than once, far away.
---@return string text the status bar's left-hand side
local function status()
    local ip = M.net and M.net.ip or nil
    if M.state=="serving" and ip then
        -- Both services always run in their own worker VMs, so there is no
        -- degraded-mode marker to show: the endpoints are the status.
        return ("RPC %s:%d    FTP %s:%d"):format(ip,REPL_PORT,ip,FTP_PORT)
    end
    local label = LABEL[M.state] or M.state:upper()
    if M.state=="ui-only" then
        return label .. "  (unknown binary image, network services disabled)"
    end
    if ip then return ("%s   %s"):format(label,ip) end
    return label
end

-- Which service events are worth a line.
--
-- The console shows about forty rows, and a single FTP session used to
-- spend ten of them on USER/TYPE/PASV/data-connect bookkeeping - enough
-- to push the boot banner and the module hashes off the screen before an
-- operator could read them. Those are the lines that say WHAT IS RUNNING,
-- so they are the ones worth protecting.
--
-- Kept: anything that went wrong, anything that moved bytes, and the
-- arrival and departure of a session. Dropped: the protocol chatter in
-- between, which the peer already knows and which says nothing an
-- operator could act on.
local LOUD = {connect=true, disconnect=true, transfer=true,
              error=true, reject=true, timeout=true}

---@param message string why startup could not finish
---@return boolean ok always false; it is the caller's return value
local function startup_error(message)
    if M.recovering then
        M.net_pending=true
        M.net_retry=love.timer.getTime()+1
        if message~=M.last_retry_error then
            M.last_retry_error=message
            log.warn("NET", "reconnect pending: "..message)
        end
        return false
    end
    log.error("APP", message)
    return false
end

-- Worker status has a small protocol vocabulary. Its first word, not a
-- substring of arbitrary prose, selects the severity; the service remains
-- the same facility whether the event came from main or its worker.
---@param facility string RPC or FTP
---@param line string worker status record
---@return nil
local function worker_status(facility,line)
    local kind=line:match("^(%u+)")
    local method=(kind=="FATAL" or kind=="ERROR" or kind=="HALT")
        and log.error or kind=="READY" and log.success or
        kind=="STOPPED" and log.warn or log.info
    method(facility,line)
end

-- The environment a forwarded main-target eval runs in. RPC itself is
-- served only in its worker VM; this is the one piece that must execute on
-- the main thread, because the chunk inspects live main-thread state.
---@param out string[] collects whatever the evaluated chunk prints
---@return table env chunk environment, falling through to _G
local function main_eval_env(out)
    ---@param ... any values the chunk printed, tab-joined into one line
    ---@return nil
    local env={__LAUNCHER=M,print=function(...)
        local parts={}
        for i=1,select("#",...) do
            parts[#parts+1]=tostring(select(i,...))
        end
        out[#out+1]=table.concat(parts,"\t")
    end}
    setmetatable(env,{__index=_G})
    return env
end

-- Explain a worker that would not start. A worker that fails is a network
-- error, not a cue to serve from the main thread: there is no main-thread
-- server. The one state this project cannot recover from over the network
-- is "no RPC and no FTP", so a failure is reported loudly and the launcher
-- retries, rather than quietly losing the recovery property the worker
-- exists for.
--
-- The step-by-step transcript is collected rather than logged while a
-- worker is coming up, because a healthy start is worth one line and
-- twelve would cost an operator the boot banner and the module hashes.
-- When it does NOT come up, every one of those lines is the diagnosis,
-- so they are printed then.
---@param tag string service prefix, "RPC" or "FTP"
---@param why any the reason the host returned, stringified
---@param lines string[]? the collected startup transcript, when the host
---                        produced one
---@return nil
local function report_worker_failure(tag, why, lines)
    log.error(tag, "worker did not start: " .. tostring(why))
    if type(lines) == "table" then
        for _, line in ipairs(lines) do
            log.info(tag, "startup: " .. line)
        end
    end
end

-- Start RPC in its own thread. There is no main-thread server to fall back
-- to: the worker is mandatory because main blocks for any native call it
-- makes, for a console repaint, and indefinitely if the research tooling
-- wedges it. A recovery channel that shares that fate is not one.
--
-- Every supported image declares the native-call chain and the ordering,
-- timer and thread offsets a worker needs; an image that did not would
-- already have been refused at resolve. The worker's own timer calibration
-- and arbiter bind are the real native-call exercise, and their failure is
-- reported. nil here is a network error the caller retries, not a downgrade.
---@param ffi table the LuaJIT ffi module
---@param info launcher.resolve.image resolved image the worker is pinned to
---@param socket table socket adapter, as services.adapter built it
---@return table? host rpc_host worker handle; nil is a failure to report
local function start_rpc(ffi, info, socket)
    if not (love.thread and love.thread.newThread) then
        log.error("RPC", "love.thread unavailable; cannot host the RPC worker")
        return nil
    end
    ---@return table? host
    ---@return string? reason
    ---@return string[]? lines
    -- pcall prepends its own success flag, and start_worker returns THREE
    -- values, so capturing three here shifted every name by one: `lines`
    -- received the reason and the transcript was dropped on the floor -
    -- which is why the diagnosis below never printed anything.
    local ok, host, why, lines = pcall(function()
        return rpc_host.start_worker({
            thread = love.thread,
            worker = require("launcher.worker"),
            shared_memory = require("launcher.shared_memory"),
            cross_thread = require("launcher.cross_thread"),
            sync = require("launcher.sync"),
            ffi = ffi,
            info = info,
            call_api = M.call,
            ---@param target integer absolute address to call
            ---@param args table? up to eight general-purpose arguments
            ---@return any result
            call = function(target, args)
                return require("launcher.native_call").gp_invoke(
                    ffi, love.graphics.present, info, target, args or {})
            end,
            clock = love.timer.getTime,
            wait = love.timer.sleep,
            port = REPL_PORT,
            ip = socket.ip,
            build_id = require("launcher.fingerprint").compute(),
            -- Startup chatter is COLLECTED, not logged. A healthy start
            -- is worth one line; the step-by-step transcript is only
            -- interesting when it stops partway, and that is exactly when
            -- it gets printed.
            ---@return nil
            on_status = function() end,
        })
    end)
    if not ok then
        log.error("RPC", "worker start raised: " .. tostring(host))
        return nil
    end
    if not host then
        report_worker_failure("RPC", why or "unavailable", lines)
        return nil
    end
    log.stage("rpc-worker", ("port=%d hz=%.0f"):format(REPL_PORT,
        host.timer_hz or 0))
    -- Published on the launcher table too, under the same name a worker's
    -- table uses. It is measured once, here, because only this thread has a
    -- clock to measure against; anything that needs it then reads it from
    -- whichever state it is in rather than measuring again against whatever
    -- that state happens to have. The counter runs at different rates on
    -- different consoles, so a second measurement is how intervals get
    -- silently rescaled.
    M.timer_hz = host.timer_hz
    return host
end


-- Start FTP in its own thread. Like RPC there is no main-thread server;
-- unlike RPC this worker brings a SECOND filesystem writer into existence,
-- and two concurrent writers crash this port's PhysFS. The worker only
-- starts once a two-party lock is established, and main immediately puts
-- its own log and stage writes behind the same lock. A failure here is a
-- reported network error, not a single-writer main-thread service.
---@param ffi table the LuaJIT ffi module
---@param info launcher.resolve.image resolved image the worker is pinned to
---@param socket table socket adapter, as services.adapter built it
---@return table? host ftp_host worker handle; nil is a failure to report
local function start_ftp(ffi, info, socket)
    if not (love.thread and love.thread.newThread) then
        log.error("FTP", "love.thread unavailable; cannot host the FTP worker")
        return nil
    end
    ---@return table? host
    ---@return string? reason
    ---@return string[]? lines
    -- Three returns from start_worker, plus pcall's flag: see start_rpc.
    local ok, host, why, lines = pcall(function()
        return ftp_host.start_worker({
            thread = love.thread,
            worker = require("launcher.worker"),
            shared_memory = require("launcher.shared_memory"),
            sync = require("launcher.sync"),
            lock = require("launcher.lock"),
            ffi = ffi, info = info,
            call_api = M.call,
            ---@param target integer absolute address to call
            ---@param args table? up to eight general-purpose arguments
            ---@return any result
            call = function(target, args)
                return require("launcher.native_call").gp_invoke(
                    ffi, love.graphics.present, info, target, args or {})
            end,
            clock = love.timer.getTime,
            wait = love.timer.sleep,
            port = FTP_PORT, passive_port = PASV_PORT,
            ip = socket.ip,
            build_id = require("launcher.fingerprint").compute(),
            -- Collected rather than logged; printed only if it fails.
            ---@return nil
            on_status = function() end,
        })
    end)
    if not ok then
        log.error("FTP", "worker start raised: " .. tostring(host))
        return nil
    end
    if not host then
        report_worker_failure("FTP", why or "unavailable", lines)
        return nil
    end
    -- From here main is no longer the only writer. Its log and stage
    -- records go through the same lock the worker holds; doing this after
    -- the worker is already running would leave a window where both write
    -- freely, which is exactly the crash.
    local locked = require("launcher.locked_filesystem").wrap(love.filesystem,
        host.lock, {timeout = 5, clock = love.timer.getTime})
    log.set_filesystem(locked)
    M.locked_fs = locked
    log.stage("ftp-worker", ("port=%d pasv=%d"):format(FTP_PORT, PASV_PORT))
    return host
end

-- Pump the worker-hosted FTP from the main thread.
--
-- Two jobs, both bounded: drain its status channel so worker lines reach
-- the console log, and notice if it stopped. Neither may run unbounded -
-- this is the thread that draws.
---@param host table the ftp_host worker handle
---@return nil
local function service_ftp_worker(host)
    ---@param line string one status line the worker pushed
    ---@return nil
    ftp_host.drain_status(host, function(line)
        -- The worker reports events; only ones worth reading reach the log,
        -- the worker reports events; only ones worth reading reach the log.
        local kind, detail = line:match("^EV (%S+) ?(.*)$")
        if kind then
            if LOUD[kind] then
                local method = kind == "error" and log.error or
                               (kind == "reject" or kind == "timeout")
                                   and log.warn or
                               kind == "transfer" and log.success or log.info
                method("FTP", kind .. " " .. detail)
            end
        else
            worker_status("FTP", line)
        end
    end)
    if host.stopped then
        log.warn("FTP", "worker stopped; requesting a service rebind")
        -- Keep the host anchored until reconnect() has recorded it as a
        -- retiring worker. Dropping it here advertises a dead FTP endpoint
        -- forever if no unrelated focus/IP event triggers a rebind.
        log.set_filesystem(nil)
        M.locked_fs = nil
        M.dead_worker_reason = "FTP worker stopped"
    end
end

---@param host table the rpc_host worker handle
---@return nil
local function service_rpc_worker(host)
    ---@param line string one status line the worker pushed
    ---@return nil
    rpc_host.drain_status(host, function(line)
        -- RPC's own per-request events stay off the console for the same
        -- reason FTP's do: they are the busiest thing the launcher does
        -- and they say nothing an operator can act on.
        worker_status("RPC", line)
    end)
    if host.stopped then
        log.warn("RPC", "worker stopped; requesting a service rebind")
        M.dead_worker_reason = "RPC worker stopped"
        return
    end
    require("launcher.eval_bridge").serve(
        {requests = host.requests, replies = host.replies},
        ---@param chunk string source the worker forwarded for main-thread eval
        ---@param quota number? the bridge's own budget; this runner needs none
        ---@return boolean ok
        ---@return any value the chunk's first result, or an error record
        ---@return string? output whatever the chunk printed
        function(chunk, quota)
            local fn, err = loadstring(chunk, "@main-eval")
            if not fn then return false, {code = 100, message = tostring(err)} end
            local out = {}
            local env = main_eval_env(out)
            if setfenv then setfenv(fn, env) end
            local ok, value = pcall(fn)
            if not ok then
                return false, {code = 101, message = tostring(value),
                               data = {output = #out > 0
                                       and table.concat(out, "\n") or nil}}
            end
            return true, value, #out > 0 and table.concat(out, "\n") or nil
        end, 4)
end

---@param ffi table the LuaJIT ffi module
---@param info launcher.resolve.image resolved image the socket layer calls through
---@return boolean serving false when the services are not up, pending included
local function start_network(ffi, info)
    M.net_pending=false
    local socket = M.net or services.adapter({
        socket=require("launcher.socket"), ffi=ffi, victim=love.graphics.present,
        info=info})
    M.net=socket
    socket.phase=log.phase -- setup breadcrumbs only, never per-frame poll
    local ok, why=socket:initialize()
    if not ok then
        if type(why)=="string" and why:find("^pending:") then
            M.net_pending=true
            M.net_retry=love.timer.getTime()+0.25
            socket.phase=nil
            if not M.net_pending_logged then
                M.net_pending_logged=true
                log.info("NET", "waiting for an IP; will continue without relaunch")
            end
            return false
        end
        socket.phase=nil
        return startup_error("network initialization: "..tostring(why))
    end
    log.info("NET", "IP "..tostring(socket.ip).."; socket pool initialized")
    -- One all-or-nothing bind: a partial bind would leak listeners, and a
    -- leaked listener holds its port until the process really restarts.
    -- No port is bound here yet. Each service binds its own in whichever
    -- VM actually serves it: binding twice would leave a listener owned
    -- by nobody, and a leaked listener holds its port until the process
    -- really restarts.
    -- Both services run ONLY in their own worker VMs, which bind their own
    -- listeners. This thread binds nothing: there is no main-thread server.
    socket.phase=nil
    ---@return nil
    local built, err=pcall(function()
        M.rpc_worker=start_rpc(ffi,info,socket)
        assert(M.rpc_worker, "RPC worker did not start")
        M.ftp_worker=start_ftp(ffi,info,socket)
        assert(M.ftp_worker, "FTP worker did not start")
    end)
    if not built then
        if M.rpc_worker then rpc_host.stop(M.rpc_worker,"startup failed") end
        if M.ftp_worker then ftp_host.stop(M.ftp_worker,"startup failed") end
        M.rpc_worker,M.ftp_worker=nil,nil
        log.set_filesystem(nil)
        M.locked_fs=nil
        return startup_error("server construction: "..tostring(err))
    end
    M.listeners={}
    -- Each service owns its own ready event, served from its own worker.
    -- NET names only their shared listener state.
    log.success("RPC", ("ready %s:%d"):format(socket.ip or "?",REPL_PORT))
    log.success("FTP", ("ready %s:%d / PASV :%d"):format(
        socket.ip or "?",FTP_PORT,PASV_PORT))
    M.recovering,M.net_pending_logged,M.last_retry_error,M.io_errors,M.wake_pending=
        false,false,nil,0,false
    M.next_ip_check=love.timer.getTime()+IP_CHECK_SECONDS
    log.phase("net:serving")
    return true
end


---@return boolean serving false for ui-only, a pending network, or an error
local function bring_up()
    local ok_ffi,ffi=pcall(require,"ffi")
    if not ok_ffi then log.error("APP", "LuaJIT ffi unavailable");return false end
    M.ffi=ffi
    -- Run a one-shot binary probe if probe.lua exists. The probe writes
    -- launcher_diag.txt with raw bytes at key addresses, then deletes itself so it
    -- never runs twice. This is the mechanism for profiling a new game
    -- version without needing keys or an NSP decryptor.
    local probe_src = love.filesystem.read("probe.lua")
    if probe_src then
        ---@return nil
        local probe_ok, probe_err = pcall(function()
            local fn = assert(loadstring(probe_src, "@probe.lua"))
            fn(ffi, log)
        end)
        if not probe_ok then log.error("PROBE", tostring(probe_err)) end
        pcall(love.filesystem.remove, "probe.lua")
    end
    local info,why=resolve.resolve(ffi)
    if not info then
        -- Unknown binary: show the console with the manifest and the reason,
        -- but do NOT crash. The save is intact, the UI renders, and an
        -- operator can still read the log. This matters for sysNAND
        -- transfers and for Switch 2 compat-mode images we haven't profiled.
        log.error("GAME", "native path unavailable: "..tostring(why))
        log.info("GAME", "UI remains active; network services require a known image")
        -- No RPC here, so the manifest cannot be pulled with a payload: this
        -- is the one place the per-file hashes have to go to the screen.
        log.dump_manifest()
        M.state = "ui-only"
        return false
    end
    M.info=info
    M.call=call.install(love,ffi,love.graphics.present,info)
    -- The wall clock, from the SDK. One reading dates every line already on
    -- the screen; from here on M.tick re-reads it at the network poll's pace
    -- to notice a suspend the monotonic timer did not count.
    do
        local reader,bind_why=require("launcher.wallclock").bind(ffi,info,M.call.declare)
        local now,read_why
        if reader then now,read_why=reader() end
        if now then
            M.wallclock=reader
            log.set_wall(now)
            log.info("SYS","wall clock "..os.date("!%Y-%m-%d %H:%M:%S",now).." UTC")
        else
            log.warn("SYS","no wall clock, log times stay uptime: "..
                     tostring(bind_why or read_why))
        end
    end
    -- Durable stage committer. LAZY by design: the mount-table walk reads
    -- live image memory and must not run during boot (or in host-side
    -- tests with a stubbed sdk base); it resolves on the first stage
    -- record and caches the outcome. Unavailability is logged once,
    -- never fatal - stages simply append without a commit.
    do
        local okc, save_commit = pcall(require, "launcher.save_commit")
        if okc then
            local state, commit, why = "unresolved", nil, nil
            local last_mount_failure
            local accessor_box = {}
            ---@return boolean? committed nil when there is nothing to commit through
            ---@return string? reason why the stage was not committed
            log.set_committer(function()
                if state ~= "armed" then
                    local accessor
                    accessor, why = save_commit.find_save_accessor(ffi, info)
                    if not accessor then
                        -- Arco's save mount table is not initialized at the
                        -- first launcher stages. Keep the resolver pending
                        -- and try again on the next stage instead of
                        -- permanently caching that early state.
                        local reason = tostring(why)
                        if reason ~= last_mount_failure then
                            log.info("SYS", "Crash breadcrumb commit deferred: " ..
                                     reason .. "; will retry")
                            last_mount_failure = reason
                        end
                        return nil, why
                    else
                        commit = M.call.declare("uint32_t", {"void *"},
                            info.sdk_base + info.off.save_commit)
                        accessor_box[1] = accessor
                        state = "armed"
                        if last_mount_failure then
                            log.info("SYS", "Crash breadcrumb commit is ready")
                            last_mount_failure = nil
                        end
                    end
                end
                if state ~= "armed" then return nil, why or "unavailable" end
                local rc = commit(accessor_box[1])
                if rc ~= 0 then
                    return nil, ("commit result 0x%x"):format(tonumber(rc) % 2 ^ 32)
                end
                return true
            end)
        else
            log.warn("SYS", "Crash breadcrumbs unavailable: save commit module missing")
        end
    end
    -- LÖVE's window screensaver flag is not Horizon's auto-sleep setting.
    -- Use the exact-image applet SelfController API, with Result + readback;
    -- a failure leaves the launcher running, not the title aborted.
    ---@return launcher.awake.section? section
    ---@return string? reason
    local bound,awake_or_why,awake_why=pcall(function() return require("launcher.awake").new(M) end)
    if bound and awake_or_why then
        M.awake=awake_or_why
        local enabled,why=M.awake:enable()
        if not enabled then
            log.warn("OPERATOR", "Auto-sleep is still enabled. Disable it in " ..
                     "System Settings before a long operation. " .. tostring(why))
        end
    elseif info.off and info.off.auto_sleep_getter then
        log.warn("OPERATOR", "Auto-sleep control failed. Disable it in " ..
                 "System Settings before a long operation. " ..
                 tostring(bound and awake_why or awake_or_why))
    end
    return start_network(ffi,info)
end

---@param why any the failure that stopped the services, stringified
---@return nil
local function halt_network(why)
    log.error("NET", "network stopped: "..tostring(why))
    if M.rpc_worker then rpc_host.stop(M.rpc_worker,"server stopped") end
    if M.ftp_worker then ftp_host.stop(M.ftp_worker,"server stopped") end
    M.rpc_worker,M.ftp_worker=nil,nil
    log.set_filesystem(nil)
    M.locked_fs=nil
    M.listeners=nil
    M.state="network-error"
end

---@param reason string what prompted the rebind, logged verbatim
---@return nil
local function reconnect(reason)
    if M.state~="serving" then return end
    log.warn("NET", "rebinding after "..reason)
    -- Stopping a worker is a REQUEST: it does not see it until its loop
    -- comes round. The new worker will try to bind the same port, so the
    -- old one must be gone first - otherwise a rebind silently costs the
    -- service it was meant to restore. They are parked here and waited
    -- for in the connecting state, from the tick, rather than slept on.
    M.retiring={}
    if M.rpc_worker then
        rpc_host.stop(M.rpc_worker,"network resume")
        M.retiring[#M.retiring+1]={host=M.rpc_worker,tag="RPC"}
    end
    if M.ftp_worker then
        ftp_host.stop(M.ftp_worker,"network resume")
        M.retiring[#M.retiring+1]={host=M.ftp_worker,tag="FTP"}
    end
    M.rpc_worker,M.ftp_worker=nil,nil
    -- Main is the only writer again the moment the FTP worker is told to
    -- go: keeping the lock would mean blocking on a partner that is
    -- leaving, and the lock's own deadline would turn every log line into
    -- a timeout.
    log.set_filesystem(nil)
    M.locked_fs=nil
    M.retire_deadline=love.timer.getTime()+RETIRE_SECONDS
    M.listeners=nil
    M.state="connecting"
    M.recovering,M.net_pending,M.net_pending_logged=true,true,false
    M.net_retry=love.timer.getTime()+0.1
    M.io_errors=0
    log.phase("app:connecting")
end

---@param visible boolean whether the title is now focused/shown
---@return nil
local function visibility_event(visible)
    if not visible then
        M.was_hidden=true
        if M.awake then
            local ok,why=M.awake:disable()
            if not ok then log.warn("SYS", "auto-sleep release: "..tostring(why)) end
        end
    elseif M.was_hidden then
        M.was_hidden=false;M.wake_pending=true
        if M.awake then
            local ok,why=M.awake:enable()
            if not ok then log.warn("SYS", "auto-sleep restore: "..tostring(why)) end
        end
    end
end

---@return nil
local function shutdown()
    if M.awake then
        local ok,why=M.awake:disable()
        if not ok then log.warn("SYS", "auto-sleep release: "..tostring(why)) end
    end
end

---@param label string what is being attempted, for the error line
---@param fn function
---@param ... any arguments for fn
---@return boolean ok true only when fn returned true and did not raise
local function attempt(label,fn,...)
    local ok,result=pcall(fn,...)
    if not ok then
        log.error("APP", label..": "..tostring(result))
        return false
    end
    return result == true
end

---@param dt number seconds since the previous frame; unused, the work is clock-driven
---@return nil
function M.tick(dt)
    hooks.verify()
    -- Whatever any other state wanted on the screen. Bounded, because this is
    -- the thread that draws: a worker publishing faster than the console
    -- redraws must not be able to hold a frame.
    log.drain_sink()
    local monotonic=love.timer.getTime()
    if M.state=="serving" and M.last_tick and
       (monotonic<M.last_tick or monotonic-M.last_tick>WAKE_GAP_SECONDS) then
        M.wake_pending=true
    end
    M.last_tick=monotonic
    -- A suspend the monotonic timer did not count shows up as the SDK's wall
    -- clock running ahead of it. Asked at the network poll's pace, not every
    -- frame; the log takes the reading either way, so lines after a suspend
    -- carry the right time.
    if M.state=="serving" and M.wallclock and monotonic>=(M.next_wall_check or 0) then
        M.next_wall_check=monotonic+IP_CHECK_SECONDS
        local now=M.wallclock()
        if now and log.set_wall(now)>WAKE_GAP_SECONDS then M.wake_pending=true end
    end
    if M.wake_pending and M.state=="serving" then
        M.wake_pending=false
        if M.awake then
            local ok,why=M.awake:on_resume()
            if ok==nil then log.warn("SYS", "auto-sleep wake check: "..tostring(why)) end
        end
        reconnect("sleep/wake or focus resume")
        return
    end
    -- A Wi-Fi roam can change the DHCP address without changing focus, time
    -- continuity or the listen sockets' poll status. Check NIFM at a bounded
    -- interval: rebind every listener and drop old sessions on an address
    -- change or loss, rather than showing an unreachable stale IP forever.
    if M.state=="serving" and monotonic >= (M.next_ip_check or 0) then
        M.next_ip_check=monotonic+IP_CHECK_SECONDS
        local old_ip=M.net.ip
        local ready,why=M.net:refresh_ip()
        if not ready then
            reconnect("NIFM IP unavailable: "..tostring(why))
            return
        end
        if M.net.ip~=old_ip then
            reconnect("IP changed "..tostring(old_ip).." -> "..tostring(M.net.ip))
            return
        end
    end
    if M.state=="first-frame" then
        if M.frame_ready then
            M.state="identifying"
            log.identify_build()
        end
        return
    end
    if M.state=="identifying" then
        local started=attempt("startup",bring_up)
        M.state=started and "serving" or (M.net_pending and "connecting" or "network-error")
        log.phase("app:"..M.state)
    elseif M.state=="connecting" and M.retiring and #M.retiring>0 then
        -- Waiting for the previous workers to release their ports.
        for i=#M.retiring,1,-1 do
            local entry=M.retiring[i]
            ---@param line string a status line the retiring worker left behind
            ---@return nil
            if worker_host.stopped(entry.host,function(line)
                   worker_status(entry.tag,line) end) then
                table.remove(M.retiring,i)
            end
        end
        if #M.retiring==0 then
            log.info("NET", "previous workers released their listeners")
        elseif love.timer.getTime()>=(M.retire_deadline or 0) then
            -- Say so rather than rebind silently: the bind that follows
            -- may fail, and this is the reason it did.
            local tags={}
            for _,entry in ipairs(M.retiring) do tags[#tags+1]=entry.tag end
            log.warn("NET", ("%s did not confirm shutdown in %ds; rebinding anyway")
                :format(table.concat(tags,", "),RETIRE_SECONDS))
            M.retiring={}
        end
    elseif M.state=="connecting" and love.timer.getTime()>=M.net_retry then
        local started=attempt("network retry",start_network,M.ffi,M.info)
        if started then M.state="serving";log.phase("app:serving")
        elseif not M.net_pending then M.state="network-error";log.phase("app:network-error") end
    end
    if M.state~="serving" then return end
    -- Each service runs in its own worker VM; this thread only pumps the
    -- status drain and the forwarded main-target eval. A failure on THIS
    -- side is the bridge, not the worker's socket, so the service keeps
    -- serving while the error is logged.
    if M.rpc_worker then
        local rok,why=pcall(service_rpc_worker,M.rpc_worker)
        if not rok then log.error("RPC", "main-side service error: "..tostring(why)) end
    end
    if M.ftp_worker then
        local fok,why=pcall(service_ftp_worker,M.ftp_worker)
        if not fok then log.error("FTP", "main-side service error: "..tostring(why)) end
    end
    if M.dead_worker_reason then
        local reason=M.dead_worker_reason
        M.dead_worker_reason=nil
        reconnect(reason)
        return
    end
end

---@return launcher.app launcher the table published as __LAUNCHER
function M.boot()
    -- This is the state that draws, so lines logged here go straight to the
    -- console and lines logged anywhere else are routed to it. Said once, at
    -- boot, so no caller anywhere has to know which state it is in.
    log.claim_console()
    if rawget(_G,"__LAUNCHER") then return rawget(_G,"__LAUNCHER") end
    rawset(_G,"__LAUNCHER",M)
    -- os.time, os.date and os.clock answer from the launcher's clock from
    -- here on, so they mean the same on every title (see launcher.stdtime).
    require("launcher.stdtime").install(os,log)
    -- And a module that does not exist is an error rather than an abort
    -- (see launcher.stdrequire).
    require("launcher.stdrequire").install(package)
    console.clock = M.clock
    hooks.install({update=M.tick,status=status,focus=visibility_event,
                   visible=visibility_event,quit=shutdown,
                   ---@return nil
                   frame_drawn=function() M.frame_ready=true end})
    return M
end

return M
