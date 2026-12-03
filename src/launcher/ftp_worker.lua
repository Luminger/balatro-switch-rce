-- The FTP server, running in its own love.thread VM.
--
-- A thread program, not a module: love.thread runs this file top to
-- bottom in a fresh Lua state, so it assumes nothing - no package.path
-- into the save, no launcher table, no love.graphics, no love.timer - and builds what
-- it needs through launcher.worker.
--
-- WHY FTP IS HERE. Transferring a file is a long sequence of socket and
-- filesystem work. Done on the main thread it competes with the console,
-- with the launcher's own tick, and with anything the research tooling is
-- doing; done here it competes with nothing. It also means a wedged main
-- thread still leaves a way to read the logs off the console and replace
-- a broken module.
--
-- EVERY FILESYSTEM CALL IS LOCKED. Main writes the log and the stage
-- records, this thread writes uploads: measured on console, two
-- concurrent writers crash the process - main on its 1st iteration and
-- this side on its 13th - so both ends hold the same two-party lock.
-- There is no unlocked path to the filesystem in this file.
--
-- MOUNTS ARE NOT SET UP HERE. The launcher ships the mount ROUTER; a
-- save-mount backend belongs to the research side and is injected at
-- runtime when it is wanted. Nothing auto-loads.
local ctl = love.thread.getChannel("launcher_ftp_ctl")
local status = love.thread.getChannel("launcher_ftp_status")

-- Everything this thread has to say leaves over the status channel: the
-- log is main's file and this side may only reach the filesystem through
-- the lock, which does not exist yet at this point in the program.
---@param message any
---@return nil
local function say(message) status:push(tostring(message)) end
---@param message any
---@return nil
local function fatal(message) say("FATAL " .. tostring(message)) end

---@param name string path inside the save, e.g. "launcher/worker.lua"
---@return string? source nil when the file is missing or empty
local function read_module(name)
    local src = love.filesystem.read(name)
    if type(src) ~= "string" or #src == 0 then return nil end
    return src
end

---@return table worker launcher.worker, also left in package.loaded
local ok_boot, worker = pcall(function()
    local src = read_module("launcher/worker.lua")
    assert(src, "cannot read launcher/worker.lua")
    local mod = assert(loadstring(src, "@worker/launcher/worker.lua"))()
    package.loaded["launcher.worker"] = mod
    return mod
end)
if not ok_boot then fatal("bootstrap: " .. tostring(worker)) return end

-- The keys launcher/ftp_host.lua pushes down the control channel before
-- "go". Everything not in the required list has a fallback here.
---@class launcher.ftp_worker.config
---@field sdk_base integer nnSdk's base address in this process
---@field off string chunk returning the offsets table, compiled in this VM
---@field signatures string chunk returning resolved gadget signatures
---@field version string? nnSdk version main resolved
---@field port integer control port
---@field passive_port integer data port
---@field ip string the address PASV advertises to clients
---@field build_id string
---@field timer_hz number ticks per second of the generic timer
---@field barrier_offset integer? override for the barrier stub
---@field lock_address integer shared memory holding the two-party lock
---@field lock_timeout number? seconds before a refused lock fails an op
---@field idle_sleep number? seconds to sleep when the server has no work

local cfg, why = worker.receive_config(ctl,
    {"sdk_base", "off", "signatures", "sleep_bytes", "port", "passive_port", "ip", "build_id",
     "timer_hz", "lock_address"})
if not cfg then fatal("config: " .. tostring(why)) return end
---@cast cfg launcher.ftp_worker.config
say(("config port=%d pasv=%d sdk=0x%x"):format(cfg.port, cfg.passive_port,
                                               cfg.sdk_base))

local ffi_ok, ffi = pcall(require, "ffi")
if not (ffi_ok and type(ffi) == "table" and ffi.cast) then
    fatal("no ffi module in this worker state") return
end

local mods, mod_why = worker.load_modules(read_module, {
    {"launcher/jank_ffi.lua", "launcher.jank_ffi"},
    {"launcher/native_call.lua", "launcher.native_call"},
    {"launcher/socket_types.lua", "launcher.socket_types"},
    {"launcher/socket.lua", "launcher.socket"},
    {"launcher/shared_memory.lua", "launcher.shared_memory"},
    {"launcher/sync.lua", "launcher.sync"},
    {"launcher/lock.lua", "launcher.lock"},
    {"launcher/locked_filesystem.lua", "launcher.locked_filesystem"},
    {"launcher/services.lua", "launcher.services"},
    {"launcher/ftp.lua", "launcher.ftp"},
    {"launcher/ftp_server.lua", "launcher.ftp_server"},
})
if not mods then fatal("modules: " .. tostring(mod_why)) return end

local info = {sdk_base = cfg.sdk_base, version = cfg.version or "1.0.1o-FULL",
              off = assert(loadstring(cfg.off, "@worker/off"))(),
              signatures = assert(loadstring(cfg.signatures, "@worker/signatures"))()}
local victim = love.filesystem.getInfo
worker.install_shims{love = love, victim = victim, ffi = ffi, info = info,
                     build_id = cfg.build_id,
                     ---@param k string
                     ---@param v any
                     ---@return nil
                     setglobal = function(k, v) rawset(_G, k, v) end}
say("phase:modules-loaded")

local ffi_call = mods["launcher.native_call"]
---@param target integer address of the native callee
---@param args any[]? the general-purpose arguments, in order
---@return table? result { raw, int32, int64 }
---@return string? why
local function call(target, args)
    return ffi_call.gp_invoke(ffi, victim, info, target, args or {})
end

local timing, timing_why = worker.timing(ffi, call, cfg.sdk_base, cfg.timer_hz, info)
if not timing then fatal("timing: " .. tostring(timing_why)) return end
say(("bridge ok: generic timer advances through this VM at %.4f MHz")
    :format(cfg.timer_hz / 1e6))

-- ----------------------------------------------------------- the lock
-- Without this there is no safe filesystem access from here at all, so a
-- failure to bind it is fatal rather than a degraded mode.
local bound, sync_why = mods["launcher.sync"].bind(ffi, {
    ---@param ret string C return type
    ---@param args string[] C argument types
    ---@param address integer address of the stub
    ---@return function callable
    ---@return table plan
    declare = function(ret, args, address)
        return ffi_call.declare(ffi, victim, info, ret, args, address)
    end}, info, {barrier_offset = cfg.barrier_offset})
if not bound then fatal("sync primitives: " .. tostring(sync_why)) return end

local lock_region = mods["launcher.shared_memory"].attach(ffi, cfg.lock_address,
                                          mods["launcher.lock"].SIZE)
local lock = mods["launcher.lock"].new(ffi, lock_region,
                                 mods["launcher.lock"].PARTY_WORKER,
                                 {barrier = bound.barrier,
                                  ---@return nil
                                  pause = function() timing.sleep(0.0002) end})
-- The timeout stops a main thread that died inside its critical section
-- from wedging this one; a refused operation is reported to the client as
-- a failure rather than performed unprotected.
local fs = mods["launcher.locked_filesystem"].wrap(love.filesystem, lock,
                                    {timeout = cfg.lock_timeout or 5,
                                     clock = timing.now})
say("filesystem lock attached")

-- -------------------------------------------------------------- serving
local services = mods["launcher.services"]
local adapter = services.adapter{socket = mods["launcher.socket"], ffi = ffi,
                                 victim = victim, info = info,
                                 dispatch = ffi_call.gp_invoke,
                                 initialized = true, ip = cfg.ip}
local fds, bind_why = services.bind(adapter, {
    {name = "ftp", port = cfg.port},
    {name = "pasv", port = cfg.passive_port}})
if not fds then fatal(tostring(bind_why)) return end
say(("listening on %s:%d (pasv :%d)"):format(tostring(cfg.ip), cfg.port,
                                             cfg.passive_port))

local server = services.ftp({io = adapter:transport(), fs = fs,
                             ftp = mods["launcher.ftp_server"]}, fds, {
    ip = cfg.ip,
    passive_port = cfg.passive_port,
    clock = timing.now,
    ---@param kind string
    ---@param detail any
    ---@return nil
    on_event = function(kind, detail)
        -- Events go to main over the status channel rather than to the
        -- log directly: the log is main's file, and this thread may only
        -- touch the filesystem through the lock.
        say(("EV %s %s"):format(tostring(kind), tostring(detail or "")))
    end,
})

say("READY")

local idle_sleep = cfg.idle_sleep or 0.005
local stop_reason = "stopped"
while true do
    if ctl:peek() == "stop" then ctl:pop() break end
    local ok_step, event = pcall(server.step, server)
    if not ok_step then
        stop_reason = "step raised: " .. tostring(event)
        break
    end
    if type(event) == "string" and event:find("^accept:") then
        -- Rebinding belongs to main, which owns the address; a listener
        -- that keeps failing is reported rather than spun on.
        stop_reason = "listener error: " .. event
        break
    end
    if event == "idle" or event == "waiting" then timing.sleep(idle_sleep) end
end

---@return nil
pcall(function() services.close_server(server, stop_reason) end)
---@return nil
pcall(function() services.unbind(adapter, {fds.ftp, fds.pasv}) end)
say("STOPPED " .. stop_reason)
