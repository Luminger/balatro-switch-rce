-- Production launcher. The first frame paints the UI before fingerprinting
-- or entering nnSdk. Then native resolution and network setup run in the
-- main state; RPC/FTP use bounded nonblocking work on subsequent frames.
local log     = require("bl.log")
local console = require("bl.console")
local hooks   = require("bl.hooks")
local resolve = require("bl.resolve")
local call    = require("bl.call")

local M = {state="first-frame", log=log, console=console, hooks=hooks}
local REPL_PORT, FTP_PORT, PASV_PORT = 9026, 5000, 5001
local IP_CHECK_SECONDS = 2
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
        return ("RPC %s:%d    FTP %s:%d"):format(ip,REPL_PORT,ip,FTP_PORT)
    end
    local label = LABEL[M.state] or M.state:upper()
    if M.state=="ui-only" then
        return label .. "  (unknown binary image, network services disabled)"
    end
    if ip then return ("%s   %s"):format(label,ip) end
    return label
end

local function events(tag)
    return function(kind, detail)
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

local function start_network(ffi, info)
    M.net_pending=false
    local socket = M.net or require("bl.socket").new(ffi,love.graphics.present,info)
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
    local rpc_fd, rpc_err=socket:listener(REPL_PORT)
    if not rpc_fd then return startup_error("RPC listener: "..tostring(rpc_err)) end
    local ftp_fd, ftp_err=socket:listener(FTP_PORT)
    if not ftp_fd then
        socket:close(rpc_fd)
        return startup_error("FTP listener: "..tostring(ftp_err))
    end
    local pasv_fd, pasv_err=socket:listener(PASV_PORT)
    if not pasv_fd then
        socket:close(rpc_fd);socket:close(ftp_fd)
        return startup_error("PASV listener: "..tostring(pasv_err))
    end
    socket.phase=nil
    local built, err=pcall(function()
        local io=socket:transport()
        local rpc_event=events("RPC")
        M.rpc=require("bl.rpc").new(io,rpc_fd,{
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
            }})
        M.ftp=require("bl.ftp_server").new(io,love.filesystem,
            ftp_fd,pasv_fd,socket.ip,PASV_PORT,nil,events("FTP"))
    end)
    if not built then
        socket:close(rpc_fd);socket:close(ftp_fd);socket:close(pasv_fd)
        log.log("[ERROR] server construction: "..tostring(err))
        return false
    end
    M.rpc_fd,M.ftp_fd,M.pasv_fd=rpc_fd,ftp_fd,pasv_fd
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
    if M.rpc then pcall(M.rpc.close,M.rpc,"server stopped") end
    if M.ftp then pcall(M.ftp.close_all or M.ftp.close,M.ftp,"server stopped") end
    if M.net then
        for _,fd in ipairs({M.rpc_fd,M.ftp_fd,M.pasv_fd}) do
            if fd then pcall(M.net.close,M.net,fd) end
        end
    end
    M.rpc,M.ftp=nil,nil
    M.state="network-error"
end

local function reconnect(reason)
    if M.state~="serving" then return end
    M.relaunch_pending,M.relaunch_ack_sent=nil,nil
    log.log("[NET] rebinding after "..reason)
    if M.rpc then pcall(M.rpc.close,M.rpc,"network resume") end
    if M.ftp then pcall(M.ftp.close_all or M.ftp.close,M.ftp,"network resume") end
    if M.net then
        for _,fd in ipairs({M.rpc_fd,M.ftp_fd,M.pasv_fd}) do
            if fd then pcall(M.net.close,M.net,fd) end
        end
    end
    M.rpc,M.ftp,M.rpc_fd,M.ftp_fd,M.pasv_fd=nil,nil,nil,nil,nil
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
function M:scheduleRelaunch()
    if self.state~="serving" or not (self.rpc and self.rpc.client)
       or self.rpc:busy() then
        return "refused: no active RPC request in a serving title"
    end
    if self.relaunch_pending then return "refused: relaunch already pending" end
    if self.ftp and self.ftp:sessions_open()>0 then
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
    elseif M.state=="connecting" and love.timer.getTime()>=M.net_retry then
        local started=attempt("network retry",start_network,M.ffi,M.info)
        if started then M.state="serving";log.phase("app:serving")
        elseif not M.net_pending then M.state="network-error";log.phase("app:network-error") end
    end
    if M.state~="serving" then return end
    local rok,rstatus=pcall(M.rpc.step,M.rpc)
    if not rok then halt_network("RPC: "..tostring(rstatus));return end
    local fok,fstatus=pcall(M.ftp.step,M.ftp)
    if not fok then halt_network("FTP: "..tostring(fstatus));return end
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
            if not M.rpc.client then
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
        if M.ftp then pcall(M.ftp.close_all,M.ftp,"title relaunch") end
        shutdown()
        for _,fd in ipairs({M.rpc_fd,M.ftp_fd,M.pasv_fd}) do
            if fd then pcall(M.net.close,M.net,fd) end
        end
        M.rpc,M.ftp=nil,nil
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
