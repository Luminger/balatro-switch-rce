-- FTP command/filesystem core; no native calls here. launcher.ftp_server supplies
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

-- One mount: a backend grafted onto a sanitized relative path below the
-- root, e.g. prefix "save/account/<uid>" served by an IPC clone.
---@class launcher.ftp.mount
---@field prefix string sanitized relative path, no leading or trailing "/"
---@field fs table backend, at least getInfo

---@class launcher.ftp.options
---@field ip string? dotted quad the PASV reply encodes
---@field port integer? shared passive listener port, for PASV and EPSV
---@field mounts launcher.ftp.mount[]? backends grafted below the root

-- What vstat answers with: a backend's getInfo result, or a synthetic
-- directory standing for a level of the mount tree no backend owns.
---@class launcher.ftp.stat
---@field type string "file" or "directory"
---@field size integer?
---@field synthetic boolean? true for a mount level, which has no backend

-- The data-connection work handle() hands back to launcher.ftp_server;
-- absent for a command answered on the control connection alone.
---@class launcher.ftp.action
---@field op "close"|"send"|"receive"
---@field path string? the sanitized path the transfer names
---@field data string? bytes to send, for op "send"
---@field max_bytes integer? upload cap, for op "receive"
---@field complete? fun(data: any): string run on the uploaded bytes, returns the reply

-- Resolve a command argument against the session's cwd: absolute when it
-- starts with "/", relative otherwise.
---@param cwd string current directory, relative to the root, no leading "/"
---@param raw any the command argument, as it arrived off the wire
---@return string? path relative to the root, "" for the root itself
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

---@param fs table default backend: love.filesystem, a locked wrapper or a double
---@param options launcher.ftp.options?
---@return table session cwd, fs, mounts and handle(line)
function M.new(fs, options)
    options = options or {}
    assert(fs, "FTP requires a filesystem")
    assert(type(fs.getInfo) == "function" and type(fs.read) == "function"
           and type(fs.write) == "function" and type(fs.remove) == "function"
           and type(fs.getDirectoryItems) == "function",
           "backend must implement getInfo/read/write/remove/getDirectoryItems")
    ---@param p any candidate mount prefix
    ---@return boolean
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
    ---@param p string path relative to the root
    ---@return string[]? children nil when p is not on the synthetic mount tree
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
    ---@param p string path relative to the root
    ---@return table backend
    ---@return string sub path within that backend
    ---@return boolean is_mount_root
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

    ---@param p string path relative to the root
    ---@return launcher.ftp.stat? info nil when nothing is there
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
    ---@param p string directory path relative to the root
    ---@return string[] entries backend items plus synthetic mount children
    local function vlist(p)
        local backend, sub, is_root = resolve(p)
        local items = backend.getDirectoryItems(is_root and "" or sub) or {}
        local kids = mount_children(p)
        if kids then
            for _, k in ipairs(kids) do items[#items + 1] = k end
        end
        return items
    end

    ---@param line any one control-connection command line
    ---@return string reply
    ---@return launcher.ftp.action? action data-connection work for the server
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
            local o1, o2 = tonumber(a or ""), tonumber(b or "")
            local o3, o4 = tonumber(c or ""), tonumber(d or "")
            -- The pattern above matches four runs of digits, so a match
            -- means all four convert; state it rather than assume it,
            -- because an unconvertible octet here would reach math.max.
            if not (o1 and o2 and o3 and o4) or type(port) ~= "number"
               or port < 1 or port > 65535
               or math.max(o1, o2, o3, o4) > 255 then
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
            -- A grafted mount need not be readable. The write commands
            -- already answer 502 for the methods they need; retrieval
            -- used to call straight through and raise inside handle.
            if not backend.read then return "502 not implemented" end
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
            -- Refused before the data connection is armed: a client should
            -- not transfer a file only to be told the mount cannot store
            -- it, and the plan's complete() would have raised instead.
            if not backend.write then return "502 not implemented" end
            return "150 opening data connection", { op = "receive", path = p,
                max_bytes = MAX_UPLOAD,
                ---@param data any the uploaded bytes
                ---@return string reply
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
