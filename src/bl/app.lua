-- Production launcher. The first frame paints the UI before fingerprinting
-- or entering nnSdk. Then native resolution and network setup run in the
-- main state; RPC/FTP use bounded nonblocking work on subsequent frames.
local log     = require("bl.log")
local console = require("bl.console")
local hooks   = require("bl.hooks")
local resolve = require("bl.resolve")
local call    = require("bl.call")
local services= require("bl.services")
local rpc_host= require("bl.rpc_host")
local ftp_host= require("bl.ftp_host")
local worker_host=require("bl.worker_host")

local M = {state="first-frame", log=log, console=console, hooks=hooks}
local REPL_PORT, FTP_PORT, PASV_PORT = 9026, 5000, 5001
local IP_CHECK_SECONDS = 2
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

-- The clock is rendered separately, right-aligned by the console.
function M.clock()
    -- Date and timezone beside the time: the process environment reports
    -- UTC (the console's user timezone is not exported to the C locale),
    -- so the label is the honest process-local zone, not a guess.
    local ok, now = pcall(os.date, "%Y-%m-%d %H:%M:%S %Z")
    return ok and now or "----.--.-- --:--:-- ---"
end

-- Serving: each service is shown as the address a client actually types,
-- so the IP appears in front of every port rather than once, far away.
local function status()
    local ip = M.net and M.net.ip or nil
    if M.state=="serving" and ip then
        -- A dagger marks RPC served from the main thread: it works, but
        -- it is the degraded mode, and that should be visible on the
        -- console rather than buried in the log.
        -- A star marks a service still served from the main thread: it
        -- works, but it is the degraded mode and should be visible on the
        -- console rather than buried in the log.
        local rmark = M.rpc_worker and "" or "*"
        local fmark = M.ftp_worker and "" or "*"
        return ("RPC %s:%d%s    FTP %s:%d%s"):format(ip,REPL_PORT,rmark,
                                                    ip,FTP_PORT,fmark)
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

local function events(tag)
    return function(kind, detail)
        if not LOUD[kind] then return end
        log.log(("[%s] %s %s"):format(tag,kind,tostring(detail or "")))
    end
end

local function startup_error(message)
    if M.recovering then
        M.net_pending=true
        M.net_retry=love.timer.getTime()+1
        if message~=M.last_retry_error then
            M.last_retry_error=message
            log.log("[NET] reconnect pending: "..message)
        end
        return false
    end
    log.log("[ERROR] "..message)
    return false
end

-- Everything environment-specific about the RPC server lives here, so the
-- same options table can be handed to a worker-hosted server later: the
-- only parts that will not cross a thread boundary are the ones that close
-- over the main-thread M (eval_env and attest), and those become channel
-- round-trips when RPC moves into its own thread.
local function rpc_options()
    local rpc_event=events("RPC")
    return {
        on_stage=function(entry, event)
            log.stage("rpc-" .. event,
                ("seq=%d method=%s"):format(entry.seq, tostring(entry.method)))
        end,
        on_event=function(kind,detail)
            rpc_event(kind,detail)
            -- Only act on an OS relaunch request when its *reply* was
            -- sent. A persistent connection may stay open, so the ack
            -- is the reply event itself, not a disconnect.
            if M.relaunch_pending and kind=="reply" then
                M.relaunch_ack_sent=true
            end
        end,
        eval_env=function(out)
            local env={BL=M,log=log.log,print=function(...)
                local parts={}
                for i=1,select("#",...) do
                    parts[#parts+1]=tostring(select(i,...))
                end
                out[#out+1]=table.concat(parts,"\t")
            end}
            setmetatable(env,{__index=_G})
            return env
        end,
        dispatch={
            attest=function()
                return {result={state=M.state,
                    build=require("bl.stamp").compute(),
                    handled=M.rpc and M.rpc.handled or 0,
                    sdk=M.info and M.info.sdk_base or 0}}
            end,
        }}
end

-- Start RPC in its own thread, falling back to this one.
--
-- The worker is preferred because main blocks: for any native call it
-- makes, for a console repaint, and indefinitely if the research tooling
-- wedges it. A recovery channel that shares that fate is not one.
--
-- The fallback exists for a different reason. "No RPC and no FTP" is the
-- one state this project cannot recover from over the network - the save
-- would have to be re-pushed over hardware - so a worker that will not
-- start degrades loudly to an in-process server instead of leaving the
-- console unreachable.
local function start_rpc(ffi, info, socket, _unused)
    if not (love.thread and love.thread.newThread) then
        log.log("[RPC] love.thread unavailable; serving from the main thread")
        return nil
    end
    -- Starting a worker means READING IMAGE MEMORY: byte-gating the timer
    -- gadget, and scanning the SDK text for a barrier. Neither is safe
    -- against a base that is not really this image - it is a fault, not an
    -- error, and pcall does not catch it. The launcher's existing rule is
    -- that the boot path never touches image memory (bl.savecommit is lazy
    -- for exactly this reason), so the discriminator is whether the native
    -- bridge has ALREADY been used successfully in this process. By this
    -- point the socket layer has made real calls through it on hardware;
    -- in a host-side harness with a stubbed base it never has.
    if not require("bl.ffi_call").ready then
        log.log("[RPC] native bridge unproven in this process; "
            .. "serving from the main thread")
        return nil
    end
    local ok, host_or_why, lines = pcall(function()
        return rpc_host.start_worker({
            thread = love.thread,
            worker = require("bl.worker"),
            shm = require("bl.shm"),
            xthread = require("bl.xthread"),
            sync = require("bl.sync"),
            ffi = ffi,
            info = info,
            call_api = M.call,
            call = function(target, args)
                return require("bl.ffi_call").gp_invoke(
                    ffi, love.graphics.present, info, target, args or {})
            end,
            clock = love.timer.getTime,
            wait = love.timer.sleep,
            port = REPL_PORT,
            ip = socket.ip,
            build_id = require("bl.stamp").compute(),
            -- Startup chatter is COLLECTED, not logged. A healthy start
            -- is worth one line; the step-by-step transcript is only
            -- interesting when it stops partway, and that is exactly when
            -- it gets printed.
            on_status = function() end,
        })
    end)
    if not ok then
        log.log("[RPC] worker start raised: " .. tostring(host_or_why))
        return nil
    end
    if not host_or_why then
        -- Degradation is logged loudly: a console serving RPC from the
        -- main thread still works, but it loses the property the worker
        -- exists for, and that must never be silent.
        report_worker_failure("RPC", lines and host_or_why or "unavailable", lines)
        log.log("[RPC] serving from the MAIN THREAD "
            .. "(no recovery channel if main wedges)")
        return nil
    end
    log.stage("rpc-worker", ("port=%d hz=%.0f"):format(REPL_PORT,
        host_or_why.timer_hz or 0))
    return host_or_why
end

-- Explain a worker that would not start.
--
-- The step-by-step transcript is collected rather than logged while a
-- worker is coming up, because a healthy start is worth one line and
-- twelve would cost an operator the boot banner and the module hashes.
-- When it does NOT come up, every one of those lines is the diagnosis,
-- so they are printed then.
local function report_worker_failure(tag, why, lines)
    log.log(("[%s] worker did not start: %s"):format(tag, tostring(why)))
    if type(lines) == "table" then
        for _, line in ipairs(lines) do
            log.log(("[%s]   %s"):format(tag, line))
        end
    end
end

-- Start FTP in its own thread, falling back to this one.
--
-- Unlike RPC, this worker brings a SECOND filesystem writer into
-- existence, and two concurrent writers crash this port's PhysFS. So the
-- worker only starts if a two-party lock could be established, and main
-- immediately puts its own log and stage writes behind the same lock. If
-- either half fails, FTP stays in this thread, where there is only one
-- writer and the question does not arise.
local function start_ftp(ffi, info, socket)
    if not (love.thread and love.thread.newThread) then return nil end
    if not require("bl.ffi_call").ready then
        log.log("[FTP] native bridge unproven in this process; "
            .. "serving from the main thread")
        return nil
    end
    local ok, host_or_why, lines = pcall(function()
        return ftp_host.start_worker({
            thread = love.thread,
            worker = require("bl.worker"),
            shm = require("bl.shm"),
            sync = require("bl.sync"),
            lock = require("bl.lock"),
            ffi = ffi, info = info,
            call_api = M.call,
            call = function(target, args)
                return require("bl.ffi_call").gp_invoke(
                    ffi, love.graphics.present, info, target, args or {})
            end,
            clock = love.timer.getTime,
            wait = love.timer.sleep,
            port = FTP_PORT, passive_port = PASV_PORT,
            ip = socket.ip,
            build_id = require("bl.stamp").compute(),
            on_status = function() end,
        })
    end)
    if not ok then
        log.log("[FTP] worker start raised: " .. tostring(host_or_why))
        return nil
    end
    if not host_or_why then
        report_worker_failure("FTP", lines and host_or_why or "unavailable", lines)
        log.log("[FTP] serving from the MAIN THREAD")
        return nil
    end
    -- From here main is no longer the only writer. Its log and stage
    -- records go through the same lock the worker holds; doing this after
    -- the worker is already running would leave a window where both write
    -- freely, which is exactly the crash.
    local locked = require("bl.lockedfs").wrap(love.filesystem,
        host_or_why.lock, {timeout = 5, clock = love.timer.getTime})
    log.set_filesystem(locked)
    M.locked_fs = locked
    log.stage("ftp-worker", ("port=%d pasv=%d"):format(FTP_PORT, PASV_PORT))
    return host_or_why
end

-- Run one tick of the worker-hosted RPC from the main thread.
--
-- Two jobs, both bounded: answer whatever main-target evals the worker has
-- forwarded, and drain its status channel so worker lines reach the
-- console log. Neither may run unbounded - this is the thread that draws.
local function service_ftp_worker(host)
    ftp_host.drain_status(host, function(line)
        ftp_host.note_event(host, line)
        -- The worker reports every event because main counts sessions
        -- from them; only the ones worth reading reach the log, and they
        -- are printed in the same shape as an in-process FTP so the
        -- output does not depend on which thread happens to be serving.
        local kind, detail = line:match("^EV (%S+) ?(.*)$")
        if kind then
            if LOUD[kind] then
                log.log(("[FTP] %s %s"):format(kind, detail))
            end
        else
            log.log("[FTP] " .. line)
        end
    end)
    if host.stopped then
        log.log("[FTP] worker stopped; no FTP until the next rebind")
        -- Main is the only writer again, so the lock is no longer needed
        -- and keeping it would mean blocking on a partner that is gone.
        log.set_filesystem(nil)
        M.locked_fs = nil
        M.ftp_worker = nil
    end
end

local function service_rpc_worker(host)
    rpc_host.drain_status(host, function(line)
        -- RPC's own per-request events stay off the console for the same
        -- reason FTP's do: they are the busiest thing the launcher does
        -- and they say nothing an operator can act on.
        if line:find("RELAUNCH-ACK", 1, true) then return end
        log.log("[RPC] " .. line)
    end)
    if host.relaunch_ack then
        host.relaunch_ack = false
        M.relaunch_ack_sent = true
    end
    if host.stopped then
        log.log("[RPC] worker stopped; no RPC until the next rebind")
        M.rpc_worker = nil
        return
    end
    require("bl.evalbridge").serve(
        {requests = host.requests, replies = host.replies},
        function(chunk, quota)
            local fn, err = loadstring(chunk, "@main-eval")
            if not fn then return false, {code = 100, message = tostring(err)} end
            local out = {}
            local env = rpc_options().eval_env(out)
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

local function start_network(ffi, info)
    M.net_pending=false
    local socket = M.net or services.adapter({
        socket=require("bl.socket"), ffi=ffi, victim=love.graphics.present,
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
                log.log("[NET] waiting for an IP; will continue without relaunch")
            end
            return false
        end
        socket.phase=nil
        return startup_error("network initialization: "..tostring(why))
    end
    log.log("[NET] IP "..tostring(socket.ip).."; socket pool initialized")
    -- One all-or-nothing bind: a partial bind would leak listeners, and a
    -- leaked listener holds its port until the process really restarts.
    -- No port is bound here yet. Each service binds its own in whichever
    -- VM actually serves it: binding twice would leave a listener owned
    -- by nobody, and a leaked listener holds its port until the process
    -- really restarts.
    local fds, order={}, {}
    socket.phase=nil
    local deps={io=socket:transport(), fs=love.filesystem,
                rpc=require("bl.rpc"), ftp=require("bl.ftp_server")}
    local built, err=pcall(function()
        -- RPC prefers its own thread; see start_rpc for why, and for why
        -- the in-process path is still here. The worker binds the RPC port
        -- inside its own VM, so this thread binds it ONLY when the worker
        -- did not start - binding it twice would leave a listener owned by
        -- nobody, and a leaked listener holds its port until the process
        -- really restarts.
        M.rpc_worker=start_rpc(ffi,info,socket)
        if not M.rpc_worker then
            local rpc_fd, rpc_why=socket:listener(REPL_PORT)
            assert(rpc_fd, "RPC listener: "..tostring(rpc_why))
            fds.rpc=rpc_fd
            order[#order+1]=rpc_fd
            M.rpc=services.rpc(deps,rpc_fd,rpc_options())
        end
        M.ftp_worker=start_ftp(ffi,info,socket)
        if not M.ftp_worker then
            local ftp_fd, ftp_why=socket:listener(FTP_PORT)
            assert(ftp_fd, "FTP listener: "..tostring(ftp_why))
            local pasv_fd, pasv_why=socket:listener(PASV_PORT)
            assert(pasv_fd, "PASV listener: "..tostring(pasv_why))
            fds.ftp, fds.pasv=ftp_fd, pasv_fd
            order[#order+1]=ftp_fd
            order[#order+1]=pasv_fd
            M.ftp=services.ftp(deps,fds,{ip=socket.ip, passive_port=PASV_PORT,
                                         on_event=events("FTP")})
        end
    end)
    if not built then
        if M.rpc_worker then rpc_host.stop(M.rpc_worker,"startup failed") end
        M.rpc_worker=nil
        services.unbind(socket,order)
        log.log("[ERROR] server construction: "..tostring(err))
        return false
    end
    M.rpc_fd,M.ftp_fd,M.pasv_fd=fds.rpc,fds.ftp,fds.pasv
    M.listeners=order
    -- One line each, naming the thing an operator cannot otherwise see:
    -- which thread serves, and the timer frequency the worker measured
    -- (its timeouts are scaled by it, so a wrong one is worth noticing).
    if M.rpc_worker then
        log.log(("[RPC] worker thread serving, timer %.4f MHz")
            :format((M.rpc_worker.timer_hz or 0)/1e6))
    end
    if M.ftp_worker then
        log.log(("[FTP] worker thread serving, filesystem lock shared with main"))
    end
    log.log(("[NET] RPC %s:%d / FTP %s:%d / PASV :%d ready, no auth")
        :format(socket.ip or "?",REPL_PORT,socket.ip or "?",FTP_PORT,PASV_PORT))
    M.recovering,M.net_pending_logged,M.last_retry_error,M.io_errors,M.wake_pending=
        false,false,nil,0,false
    M.next_ip_check=love.timer.getTime()+IP_CHECK_SECONDS
    log.phase("net:serving")
    return true
end


local function bring_up()
    local ok_ffi,ffi=pcall(require,"ffi")
    if not ok_ffi then log.log("[ERROR] LuaJIT ffi unavailable");return false end
    M.ffi=ffi
    -- Run a one-shot binary probe if bl_probe.lua exists. The probe writes
    -- bl_diag.txt with raw bytes at key addresses, then deletes itself so it
    -- never runs twice. This is the mechanism for profiling a new game
    -- version without needing keys or an NSP decryptor.
    local probe_src = love.filesystem.read("bl_probe.lua")
    if probe_src then
        local probe_ok, probe_err = pcall(function()
            local fn = assert(loadstring(probe_src, "@bl_probe.lua"))
            fn(ffi, log)
        end)
        if not probe_ok then log.log("[PROBE] error: "..tostring(probe_err)) end
        pcall(love.filesystem.remove, "bl_probe.lua")
    end
    local info,why=resolve.resolve(ffi)
    if not info then
        -- Unknown binary: show the console with the manifest and the reason,
        -- but do NOT crash. The save is intact, the UI renders, and an
        -- operator can still read the log. This matters for sysNAND
        -- transfers and for Switch 2 compat-mode images we haven't profiled.
        log.log("[IMG] native path unavailable: "..tostring(why))
        log.log("[IMG] console UI is active; RPC/FTP require a known binary image")
        M.state = "ui-only"
        return false
    end
    M.info=info
    M.call=call.install(love,ffi,love.graphics.present,info)
    -- Durable stage committer. LAZY by design: the mount-table walk reads
    -- live image memory and must not run during boot (or in host-side
    -- tests with a stubbed sdk base); it resolves on the first stage
    -- record and caches the outcome. Unavailability is logged once,
    -- never fatal - stages simply append without a commit.
    do
        local okc, savecommit = pcall(require, "bl.savecommit")
        if okc then
            local state, commit, why = "unresolved", nil, nil
            local accessor_box = {}
            log.set_committer(function()
                if state == "unresolved" then
                    local accessor
                    accessor, why = savecommit.find_save_accessor(ffi, info.sdk_base)
                    if not accessor then
                        state = "unavailable"
                        log.log("[SYS] durable stage committer unavailable: "
                            .. tostring(why))
                    else
                        commit = M.call.declare("uint32_t", {"void *"},
                            info.sdk_base + savecommit.COMMIT_OFFSET)
                        accessor_box[1] = accessor
                        state = "armed"
                        log.log("[SYS] durable stage committer armed "
                            .. "(save accessor via mount table)")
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
            log.log("[SYS] durable stage committer module missing: "
                .. tostring(savecommit))
        end
    end
    -- LÖVE's window screensaver flag is not Horizon's auto-sleep setting.
    -- Use the exact-image applet SelfController API, with Result + readback;
    -- a failure leaves the launcher running, not the title aborted.
    local bound,awake_or_why,awake_why=pcall(function() return require("bl.awake").new(M) end)
    if bound and awake_or_why then
        M.awake=awake_or_why
        local enabled,why=M.awake:enable()
        if enabled then log.log("[SYS] applet auto-sleep disabled (read back)")
        else log.log("[SYS] auto-sleep remains enabled: "..tostring(why)) end
    else
        log.log("[SYS] auto-sleep unavailable: "..tostring(bound and awake_why or awake_or_why))
    end
    return start_network(ffi,info)
end

local function halt_network(why)
    M.relaunch_pending,M.relaunch_ack_sent=nil,nil
    log.log("[ERROR] network stopped: "..tostring(why))
    if M.rpc_worker then rpc_host.stop(M.rpc_worker,"server stopped") end
    if M.ftp_worker then ftp_host.stop(M.ftp_worker,"server stopped") end
    M.rpc_worker,M.ftp_worker=nil,nil
    log.set_filesystem(nil)
    services.close_server(M.rpc,"server stopped")
    services.close_server(M.ftp,"server stopped")
    services.unbind(M.net,M.listeners)
    M.rpc,M.ftp,M.listeners=nil,nil,nil
    M.state="network-error"
end

local function reconnect(reason)
    if M.state~="serving" then return end
    M.relaunch_pending,M.relaunch_ack_sent=nil,nil
    log.log("[NET] rebinding after "..reason)
    -- Stopping a worker is a REQUEST: it does not see it until its loop
    -- comes round. The new worker will try to bind the same port, so the
    -- old one must be gone first - otherwise a rebind silently costs the
    -- service it was meant to restore. They are parked here and waited
    -- for in the connecting state, from the tick, rather than slept on.
    M.retiring={}
    if M.rpc_worker then
        rpc_host.stop(M.rpc_worker,"network resume")
        M.retiring[#M.retiring+1]={host=M.rpc_worker,tag="RPCW"}
    end
    if M.ftp_worker then
        ftp_host.stop(M.ftp_worker,"network resume")
        M.retiring[#M.retiring+1]={host=M.ftp_worker,tag="FTPW"}
    end
    M.rpc_worker,M.ftp_worker=nil,nil
    -- Main is the only writer again the moment the FTP worker is told to
    -- go: keeping the lock would mean blocking on a partner that is
    -- leaving, and the lock's own deadline would turn every log line into
    -- a timeout.
    log.set_filesystem(nil)
    M.retire_deadline=love.timer.getTime()+RETIRE_SECONDS
    services.close_server(M.rpc,"network resume")
    services.close_server(M.ftp,"network resume")
    services.unbind(M.net,M.listeners)
    M.rpc,M.ftp,M.rpc_fd,M.ftp_fd,M.pasv_fd,M.listeners=nil,nil,nil,nil,nil,nil
    M.state="connecting"
    M.recovering,M.net_pending,M.net_pending_logged=true,true,false
    M.net_retry=love.timer.getTime()+0.1
    M.io_errors=0
    log.phase("app:connecting")
end

local function visibility_event(visible)
    if not visible then
        M.was_hidden=true
        if M.awake then
            local ok,why=M.awake:disable()
            if not ok then log.log("[SYS] auto-sleep release: "..tostring(why)) end
        end
    elseif M.was_hidden then
        M.was_hidden=false;M.wake_pending=true
        if M.awake then
            local ok,why=M.awake:enable()
            if not ok then log.log("[SYS] auto-sleep restore: "..tostring(why)) end
        end
    end
end

local function shutdown()
    if M.awake then
        local ok,why=M.awake:disable()
        if not ok then log.log("[SYS] auto-sleep release: "..tostring(why)) end
    end
end

-- Called only from the main-thread RPC evaluator. Scheduling is not the
-- request itself: we must first send the reply and close that TCP client.
-- How many FTP sessions are open, wherever FTP is being served. Main
-- cannot see a worker's sockets, so the worker reports its connects and
-- disconnects and this counts them.
function M:ftp_sessions_open()
    if self.ftp_worker then return ftp_host.sessions_open(self.ftp_worker) end
    if self.ftp then return self.ftp:sessions_open() end
    return 0
end

function M:scheduleRelaunch()
    if self.state~="serving" then
        return "refused: no active RPC request in a serving title"
    end
    -- Worker-hosted RPC: main cannot see the request or the socket, so the
    -- evidence that a reply went out has to come back from the worker.
    -- Arming it here is what makes that acknowledgement specific to THIS
    -- relaunch rather than to whatever reply happens to follow.
    if self.rpc_worker then
        if self.relaunch_pending then return "refused: relaunch already pending" end
        if self:ftp_sessions_open()>0 then
            return "refused: FTP session active"
        end
        if not rpc_host.arm_relaunch(self.rpc_worker) then
            return "refused: cannot reach the RPC worker"
        end
        self.relaunch_pending=true
        self.relaunch_ack_sent=false
        return "OS relaunch queued after RPC reply (not LÖVE restart)"
    end
    if not (self.rpc and self.rpc.client) or self.rpc:busy() then
        return "refused: no active RPC request in a serving title"
    end
    if self.relaunch_pending then return "refused: relaunch already pending" end
    if self:ftp_sessions_open()>0 then
        return "refused: FTP session active"
    end
    self.relaunch_pending=true
    self.relaunch_ack_sent=false
    return "OS relaunch queued after RPC reply (not LÖVE restart)"
end

local function attempt(label,fn,...)
    local ok,result=pcall(fn,...)
    if not ok then
        log.log("[ERROR] "..label..": "..tostring(result))
        return false
    end
    return result == true
end

function M.tick(dt)
    hooks.verify()
    local monotonic=love.timer.getTime()
    local clock_ok,wall=pcall(os.time)
    if M.state=="serving" and
       ((M.last_tick and (monotonic<M.last_tick or monotonic-M.last_tick>8)) or
        (clock_ok and M.last_wall and wall-M.last_wall>8)) then
        M.wake_pending=true
    end
    M.last_tick,M.last_wall=monotonic,clock_ok and wall or nil
    if M.wake_pending and M.state=="serving" then
        M.wake_pending=false
        if M.awake then
            local ok,why=M.awake:on_resume()
            if ok==nil then log.log("[SYS] auto-sleep wake check: "..tostring(why)) end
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
            log.banner(resolve.version())
            log.log("[SYS] image identified; preparing network services")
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
            if worker_host.stopped(entry.host,function(line)
                   log.log(("[%s] %s"):format(entry.tag,line)) end) then
                table.remove(M.retiring,i)
            end
        end
        if #M.retiring==0 then
            log.log("[NET] previous workers released their listeners")
        elseif love.timer.getTime()>=(M.retire_deadline or 0) then
            -- Say so rather than rebind silently: the bind that follows
            -- may fail, and this is the reason it did.
            local tags={}
            for _,entry in ipairs(M.retiring) do tags[#tags+1]=entry.tag end
            log.log(("[NET] %s did not confirm shutdown in %ds; rebinding anyway")
                :format(table.concat(tags,", "),RETIRE_SECONDS))
            M.retiring={}
        end
    elseif M.state=="connecting" and love.timer.getTime()>=M.net_retry then
        local started=attempt("network retry",start_network,M.ffi,M.info)
        if started then M.state="serving";log.phase("app:serving")
        elseif not M.net_pending then M.state="network-error";log.phase("app:network-error") end
    end
    if M.state~="serving" then return end
    local rstatus
    if M.rpc_worker then
        local rok,why=pcall(service_rpc_worker,M.rpc_worker)
        if not rok then
            -- The worker owns its own socket; a failure on THIS side is
            -- the bridge, not the service, so RPC keeps serving.
            log.log("[RPCW] main-side service error: "..tostring(why))
        end
    elseif M.rpc then
        local rok
        rok,rstatus=pcall(M.rpc.step,M.rpc)
        if not rok then halt_network("RPC: "..tostring(rstatus));return end
    end
    local fstatus
    if M.ftp_worker then
        local fok,why=pcall(service_ftp_worker,M.ftp_worker)
        if not fok then log.log("[FTPW] main-side service error: "..tostring(why)) end
    elseif M.ftp then
        local fok
        fok,fstatus=pcall(M.ftp.step,M.ftp)
        if not fok then halt_network("FTP: "..tostring(fstatus));return end
    end
    local bad_listener=(type(rstatus)=="string" and rstatus:find("^accept:")) or
                       (type(fstatus)=="string" and fstatus:find("^accept:"))
    M.io_errors=bad_listener and ((M.io_errors or 0)+1) or 0
    if M.io_errors>=3 then reconnect("repeated listener errors");return end
    for _,message in ipairs({rstatus,fstatus}) do
        if type(message)=="string" and
           (message:find("error",1,true) or message:find("invalid",1,true)) then
            log.log("[ERROR] "..message)
        end
    end
    if M.relaunch_pending then
        if not M.relaunch_ack_sent then
            if M.rpc_worker then
                -- Worker-hosted: main cannot see the socket, so it waits
                -- for the worker's acknowledgement rather than guessing.
                return
            end
            if not M.rpc or not M.rpc.client then
                -- The connection that carried the request dropped before
                -- its reply was sent; a relaunch now would cut it blindly.
                M.relaunch_pending=nil
                log.log("[SYS] OS relaunch cancelled: RPC reply was not sent")
            end
            return
        end
        M.relaunch_pending,M.relaunch_ack_sent=nil,nil
        -- Nintendo's SDK wrapper aborts on a nonzero applet Result. Our
        -- exact-image raw method checks it and leaves the launcher serving
        -- on failure. Success is followed by a NORMAL quit, not the broken
        -- love.event.quit('restart') Lua-state teardown.
        local ok,requested,why=pcall(function()
            return require("bl.relaunch").request(M)
        end)
        if not ok or not requested then
            log.log("[ERROR] OS relaunch request: "..tostring(ok and why or requested))
            return
        end
        log.log("[SYS] OS accepted title relaunch; exiting normally")
        if M.rpc_worker then rpc_host.stop(M.rpc_worker,"title relaunch") end
        if M.ftp_worker then ftp_host.stop(M.ftp_worker,"title relaunch") end
        services.close_server(M.ftp,"title relaunch")
        shutdown()
        services.unbind(M.net,M.listeners)
        M.rpc,M.ftp,M.listeners=nil,nil,nil
        M.state="relaunching"
        love.event.quit()  -- normal process exit; OS owns the queued relaunch
    end
end

function M.boot()
    if rawget(_G,"__BL") then return rawget(_G,"__BL") end
    rawset(_G,"__BL",M)
    console.clock = M.clock
    hooks.install({update=M.tick,status=status,focus=visibility_event,
                   visible=visibility_event,quit=shutdown,
                   frame_drawn=function() M.frame_ready=true end})
    return M
end

return M
