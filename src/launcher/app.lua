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
-- The section is a launcher.awake.section; that class declares the data it
-- carries but not its enable/disable/on_resume methods, so the field stays
-- a table until it does.
---@field awake table? applet auto-sleep section, when one was bound
---@field console launcher.console
---@field log launcher.log
local M = {state="first-frame", log=log, console=console, hooks=hooks}
local uptime_start = love.timer.getTime()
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

-- The Switch C runtime may count seconds from title start instead of Unix
-- epoch. A host RPC client supplies UTC once; the monotonic timer advances it.
---@param epoch number whole Unix seconds supplied by a connected host
---@return string result
function M.sync_clock(epoch)
    epoch = tonumber(epoch)
    assert(epoch and epoch % 1 == 0 and epoch >= 1577836800
           and epoch < 4102444800, "implausible UTC epoch")
    log.set_wall_time(epoch)
    log.info("SYS", "UTC clock synced from host")
    return "UTC synced"
end

---@return string elapsed launcher time as UPTIME HH:MM:SS
function M.clock()
    local elapsed = math.max(0, math.floor(love.timer.getTime() - uptime_start))
    local hours = math.floor(elapsed / 3600)
    local minutes = math.floor(elapsed / 60) % 60
    local seconds = elapsed % 60
    return ("UPTIME %02d:%02d:%02d"):format(hours, minutes, seconds)
end

-- Serving: each service is shown as the address a client actually types,
-- so the IP appears in front of every port rather than once, far away.
---@return string text the status bar's left-hand side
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
              command=true, reply=true, error=true, reject=true, timeout=true}

---@param tag string service prefix the lines are logged under, e.g. "FTP"
---@return fun(kind: string, detail: any) sink an on_event sink for launcher.services
local function events(tag)
    ---@param kind string event name; only the ones in LOUD reach the log
    ---@param detail any stringified onto the line when present
    ---@return nil
    return function(kind, detail)
        if not LOUD[kind] then return end
        -- A PER-REQUEST RPC EVENT IS SHOWN, NOT WRITTEN. Each append to the
        -- log file is a write to the save, and a client polling a run makes
        -- the launcher append two lines per poll. The worker threads are
        -- kept off this file for that reason (see launcher.log); these
        -- events escaped it. Lifecycle events, errors and the other
        -- services' events still reach the file.
        if tag == "RPC" and (kind == "command" or kind == "reply") then
            log.shown(tag, kind .. " " .. tostring(detail or ""))
            return
        end
        local method = kind == "error" and log.error or
                       (kind == "reject" or kind == "timeout") and log.warn or
                       kind == "transfer" and log.success or log.info
        method(tag, kind .. " " .. tostring(detail or ""))
    end
end

-- The sink itself, published so that what it writes - and what it must not
-- write - is checkable without booting the network layer.
M.event_sink = events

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

-- Everything environment-specific about the RPC server lives here, so the
-- same options table can be handed to a worker-hosted server later: the
-- only parts that will not cross a thread boundary are the ones that close
-- over the main-thread M (eval_env and attest), and those become channel
-- round-trips when RPC moves into its own thread.
---@return table opts options for launcher.rpc, as services.rpc takes them
local function rpc_options()
    local rpc_event=events("RPC")
    return {
        ---@param entry table the request record: seq and method
        ---@param event string stage name, appended to "rpc-"
        ---@return nil
        on_stage=function(entry, event)
            log.stage("rpc-" .. event,
                ("seq=%d method=%s"):format(entry.seq, tostring(entry.method)))
        end,
        on_event=rpc_event,
        ---@param out string[] collects whatever the evaluated chunk prints
        ---@return table env chunk environment, falling through to _G
        eval_env=function(out)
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
        end,
        dispatch={
            ---@return table reply state, build identity, requests handled, sdk base
            attest=function()
                return {result={state=M.state,
                    build=require("launcher.fingerprint").compute(),
                    handled=M.rpc and M.rpc.handled or 0,
                    sdk=M.info and M.info.sdk_base or 0}}
            end,
        }}
end

-- Explain a worker that would not start.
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
---@param ffi table the LuaJIT ffi module
---@param info launcher.resolve.image resolved image the worker is pinned to
---@param socket table socket adapter, as services.adapter built it
---@param _unused any? nothing is passed here; the call site hands over three
---@return table? host rpc_host worker handle; nil means serve from this thread
local function start_rpc(ffi, info, socket, _unused)
    if not (love.thread and love.thread.newThread) then
        log.warn("RPC", "love.thread unavailable; serving from the main thread")
        return nil
    end
    -- Starting a worker means READING IMAGE MEMORY: byte-gating the timer
    -- gadget, and scanning the SDK text for a barrier. Neither is safe
    -- against a base that is not really this image - it is a fault, not an
    -- error, and pcall does not catch it. The launcher's existing rule is
    -- that the boot path never touches image memory (launcher.save_commit is lazy
    -- for exactly this reason), so the discriminator is whether the native
    -- bridge has ALREADY been used successfully in this process. By this
    -- point the socket layer has made real calls through it on hardware;
    -- in a host-side harness with a stubbed base it never has.
    if not require("launcher.native_call").ready then
        log.warn("RPC", "native bridge unproven; serving from the main thread")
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
        -- Degradation is logged loudly: a console serving RPC from the
        -- main thread still works, but it loses the property the worker
        -- exists for, and that must never be silent.
        report_worker_failure("RPC", why or "unavailable", lines)
        log.warn("RPC", "serving from the main thread; no recovery if main blocks")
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


-- Start FTP in its own thread, falling back to this one.
--
-- Unlike RPC, this worker brings a SECOND filesystem writer into
-- existence, and two concurrent writers crash this port's PhysFS. So the
-- worker only starts if a two-party lock could be established, and main
-- immediately puts its own log and stage writes behind the same lock. If
-- either half fails, FTP stays in this thread, where there is only one
-- writer and the question does not arise.
---@param ffi table the LuaJIT ffi module
---@param info launcher.resolve.image resolved image the worker is pinned to
---@param socket table socket adapter, as services.adapter built it
---@return table? host ftp_host worker handle; nil means serve from this thread
local function start_ftp(ffi, info, socket)
    if not (love.thread and love.thread.newThread) then return nil end
    if not require("launcher.native_call").ready then
        log.warn("FTP", "native bridge unproven; serving from the main thread")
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
        log.warn("FTP", "serving from the main thread")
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

-- Run one tick of the worker-hosted RPC from the main thread.
--
-- Two jobs, both bounded: answer whatever main-target evals the worker has
-- forwarded, and drain its status channel so worker lines reach the
-- console log. Neither may run unbounded - this is the thread that draws.
---@param host table the ftp_host worker handle
---@return nil
local function service_ftp_worker(host)
    ---@param line string one status line the worker pushed
    ---@return nil
    ftp_host.drain_status(host, function(line)
        -- The worker reports events; only ones worth reading reach the log,
        -- in the same shape whether FTP is worker- or main-thread hosted.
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
        log.warn("FTP", "worker stopped; unavailable until the next rebind")
        -- Main is the only writer again, so the lock is no longer needed
        -- and keeping it would mean blocking on a partner that is gone.
        log.set_filesystem(nil)
        M.locked_fs = nil
        M.ftp_worker = nil
    end
end

---@param host table the rpc_host worker handle
---@return nil
local function service_rpc_worker(host)
    ---@param line string one status line the worker pushed
    ---@return nil
    rpc_host.drain_status(host, function(line)
        local kind, detail = line:match("^EV (%S+) ?(.*)$")
        if kind then
            events("RPC")(kind, detail)
        else
            worker_status("RPC", line)
        end
    end)
    if host.stopped then
        log.warn("RPC", "worker stopped; unavailable until the next rebind")
        M.rpc_worker = nil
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
    local fds, order={}, {}
    socket.phase=nil
    local deps={io=socket:transport(), fs=love.filesystem,
                rpc=require("launcher.rpc"), ftp=require("launcher.ftp_server")}
    ---@return nil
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
        log.error("NET", "server construction: "..tostring(err))
        return false
    end
    M.rpc_fd,M.ftp_fd,M.pasv_fd=fds.rpc,fds.ftp,fds.pasv
    M.listeners=order
    -- Each service owns its own ready event, regardless of whether it runs
    -- on main or a worker. NET names only their shared listener state.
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
    -- Durable stage committer. LAZY by design: the mount-table walk reads
    -- live image memory and must not run during boot (or in host-side
    -- tests with a stubbed sdk base); it resolves on the first stage
    -- record and caches the outcome. Unavailability is logged once,
    -- never fatal - stages simply append without a commit.
    do
        local okc, save_commit = pcall(require, "launcher.save_commit")
        if okc then
            local state, commit, why = "unresolved", nil, nil
            local accessor_box = {}
            ---@return boolean? committed nil when there is nothing to commit through
            ---@return string? reason why the stage was not committed
            log.set_committer(function()
                if state == "unresolved" then
                    local accessor
                    accessor, why = save_commit.find_save_accessor(ffi, info)
                    if not accessor then
                        state = "unavailable"
                        log.warn("SYS", "Crash breadcrumbs may be lost: " ..
                                 tostring(why))
                    else
                        commit = M.call.declare("uint32_t", {"void *"},
                            info.sdk_base + info.off.save_commit)
                        accessor_box[1] = accessor
                        state = "armed"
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
    services.close_server(M.rpc,"server stopped")
    services.close_server(M.ftp,"server stopped")
    services.unbind(M.net,M.listeners)
    M.rpc,M.ftp,M.listeners=nil,nil,nil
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
    local rstatus
    if M.rpc_worker then
        local rok,why=pcall(service_rpc_worker,M.rpc_worker)
        if not rok then
            -- The worker owns its own socket; a failure on THIS side is
            -- the bridge, not the service, so RPC keeps serving.
            log.error("RPC", "main-side service error: "..tostring(why))
        end
    elseif M.rpc then
        local rok
        rok,rstatus=pcall(M.rpc.step,M.rpc)
        if not rok then halt_network("RPC: "..tostring(rstatus));return end
    end
    local fstatus
    if M.ftp_worker then
        local fok,why=pcall(service_ftp_worker,M.ftp_worker)
        if not fok then log.error("FTP", "main-side service error: "..tostring(why)) end
    elseif M.ftp then
        local fok
        fok,fstatus=pcall(M.ftp.step,M.ftp)
        if not fok then halt_network("FTP: "..tostring(fstatus));return end
    end
    local bad_listener=(type(rstatus)=="string" and rstatus:find("^accept:")) or
                       (type(fstatus)=="string" and fstatus:find("^accept:"))
    M.io_errors=bad_listener and ((M.io_errors or 0)+1) or 0
    if M.io_errors>=3 then reconnect("repeated listener errors");return end
    for _,entry in ipairs({{"RPC",rstatus},{"FTP",fstatus}}) do
        local facility,message=entry[1],entry[2]
        if type(message)=="string" and
           (message:find("error",1,true) or message:find("invalid",1,true)) then
            log.error(facility,message)
        end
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
    console.clock = M.clock
    hooks.install({update=M.tick,status=status,focus=visibility_event,
                   visible=visibility_event,quit=shutdown,
                   ---@return nil
                   frame_drawn=function() M.frame_ready=true end})
    return M
end

return M
