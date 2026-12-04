-- The RPC server, running in its own love.thread VM.
--
-- This is a THREAD PROGRAM, not a module: love.thread.newThread runs this
-- file top to bottom in a fresh Lua state. It must therefore assume
-- nothing - no package.path into the save, no launcher table, no love.graphics, no
-- love.timer - and build what it needs through launcher.worker.
--
-- WHY RPC LIVES HERE. The main thread blocks: for the duration of any
-- native call it makes, for a console repaint, and indefinitely if the
-- research tooling wedges it. A recovery channel that shares that fate is
-- not a recovery channel. Serving from a separate VM means the operator
-- can still reach the console when main is stuck, and can tell that it IS
-- stuck - a main-target eval that times out is the oracle.
--
-- Channels are used ONLY for spawn-time configuration and status, neither
-- of which is on a timing path. Everything else rides shared memory.
local ctl = love.thread.getChannel("launcher_rpc_ctl")
local status = love.thread.getChannel("launcher_rpc_status")

---@param message any stringified before it crosses the channel
---@return nil
local function say(message) status:push(tostring(message)) end

---@param message any
---@return nil
local function fatal(message) say("FATAL " .. tostring(message)) end

-- Load the bootstrap first; it is the only module read by hand.
---@param name string path in the save, as love.filesystem names it
---@return string? source nil when the file is missing or empty
local function read_module(name)
    local src = love.filesystem.read(name)
    if type(src) ~= "string" or #src == 0 then return nil end
    return src
end

---@return table worker the launcher.worker module
local ok_boot, worker = pcall(function()
    local src = read_module("launcher/worker.lua")
    assert(src, "cannot read launcher/worker.lua")
    local mod = assert(loadstring(src, "@worker/launcher/worker.lua"))()
    package.loaded["launcher.worker"] = mod
    return mod
end)
if not ok_boot then fatal("bootstrap: " .. tostring(worker)) return end

-- ------------------------------------------------------------- configure
local cfg, why = worker.receive_config(ctl,
    {"sdk_base", "off", "signatures", "port", "build_id",
     "eval_request", "eval_reply", "ring_capacity", "timer_hz"})
if not cfg then fatal("config: " .. tostring(why)) return end
say(("config port=%d sdk=0x%x"):format(cfg.port, cfg.sdk_base))

-- ----------------------------------------------------------- bridge up
local ffi_ok, ffi = pcall(require, "ffi")
if not (ffi_ok and type(ffi) == "table" and ffi.cast) then
    fatal("no ffi module in this worker state") return
end

local mods, mod_why = worker.load_modules(read_module, {
    {"launcher/jank_ffi.lua", "launcher.jank_ffi"},
    {"launcher/native_call.lua", "launcher.native_call"},
    {"launcher/socket_types.lua", "launcher.socket_types"},
    {"launcher/socket.lua", "launcher.socket"},
    {"launcher/json.lua", "launcher.json"},
    {"launcher/shared_memory.lua", "launcher.shared_memory"},
    {"launcher/cross_thread.lua", "launcher.cross_thread"},
    {"launcher/sync.lua", "launcher.sync"},
    {"launcher/services.lua", "launcher.services"},
    {"launcher/eval_bridge.lua", "launcher.eval_bridge"},
    {"launcher/rpc.lua", "launcher.rpc"},
})
if not mods then fatal("modules: " .. tostring(mod_why)) return end

local info = {sdk_base = cfg.sdk_base, main_base = cfg.main_base,
              app_id = cfg.app_id, identity = cfg.identity,
              profile = cfg.profile,
              version = cfg.version or "1.0.1o-FULL",
              off = assert(loadstring(cfg.off, "@worker/off"))(),
              signatures = assert(loadstring(cfg.signatures,
                                             "@worker/signatures"))()}
local victim = love.filesystem.getInfo
worker.install_shims{love = love, victim = victim, ffi = ffi, info = info,
                     build_id = cfg.build_id, timer_hz = cfg.timer_hz,
                     ---@param k string
                     ---@param v any
                     ---@return nil
                     setglobal = function(k, v) rawset(_G, k, v) end}
say("phase:modules-loaded")

local ffi_call = mods["launcher.native_call"]
---@param target integer address to dispatch to
---@param args any[]? general-purpose arguments, none by default
---@return table? result {raw, int32, int64}, or nil when dispatch failed
---@return string? reason
local function call(target, args)
    return ffi_call.gp_invoke(ffi, victim, info, target, args or {})
end

-- The clock and the sleep, since love.timer does not exist here. Binding
-- this also proves the bridge works in THIS VM before anything depends on
-- it: the gadgets are byte-gated and the timer must actually advance.
-- The timer frequency is measured by main and passed in: it differs
-- between consoles (19.2 MHz on Switch 1, 31.25 MHz here) and a wrong
-- value silently scales every timeout this worker enforces.
local timing, timing_why = worker.timing(ffi, call, cfg.sdk_base, cfg.timer_hz, cfg.version)
if not timing then fatal("timing: " .. tostring(timing_why)) return end
say(("bridge ok: generic timer advances through this VM at %.4f MHz")
    :format(cfg.timer_hz / 1e6))

-- --------------------------------------------------------- eval bridge
-- Rings into and out of the main thread, for target="main" evals only.
-- Main allocated them; this VM attaches by address, since love.thread
-- threads share one address space.
local shared_memory, cross_thread, sync = mods["launcher.shared_memory"], mods["launcher.cross_thread"], mods["launcher.sync"]
local eval_bridge = mods["launcher.eval_bridge"]

local forwarder
do
    ---@param ret string return type of the callee
    ---@param args string[] argument types of the callee
    ---@param address integer where the callee starts
    ---@return function callable
    local bound, sync_why = sync.bind(ffi, {declare = function(ret, args, address)
        return ffi_call.declare(ffi, victim, info, ret, args, address)
    end}, info, {barrier_offset = cfg.barrier_offset})
    if not bound then
        -- Not fatal: without ordering primitives the main-target eval path
        -- is unavailable, but a worker that can still serve worker-target
        -- evals is exactly the recovery channel this exists to provide.
        say("WARN no sync primitives (" .. tostring(sync_why)
            .. "); main-target evals unavailable")
    else
        local deps = {barrier = bound.barrier, wake = bound.wake,
                      wait = bound.wait}
        local req = shared_memory.attach(ffi, cfg.eval_request,
                               cross_thread.OVERHEAD + cfg.ring_capacity)
        local rep = shared_memory.attach(ffi, cfg.eval_reply,
                               cross_thread.OVERHEAD + cfg.ring_capacity)
        local tx = cross_thread.producer(ffi, req, deps)
        local rx = cross_thread.consumer(ffi, rep, deps)
        if tx and rx then
            forwarder = eval_bridge.forwarder{requests = tx, replies = rx,
                                             clock = timing.now,
                                             timeout = cfg.eval_timeout or 15}
            say("eval bridge attached")
        else
            say("WARN eval rings unusable; main-target evals unavailable")
        end
    end
end

-- -------------------------------------------------------------- serving
-- The process-global nifm/bsd:u state was initialised on the main thread;
-- this VM adopts it rather than re-running an initialisation that is
-- once-per-process.
local services = mods["launcher.services"]
local adapter = services.adapter{socket = mods["launcher.socket"], ffi = ffi,
                                 victim = victim, info = info,
                                 dispatch = ffi_call.gp_invoke,
                                 initialized = true, ip = cfg.ip}
local fds, bind_why = services.bind(adapter, {{name = "rpc", port = cfg.port}})
if not fds then fatal(tostring(bind_why)) return end
say(("listening on %s:%d"):format(tostring(cfg.ip), cfg.port))

local server = services.rpc({io = adapter:transport(), rpc = mods["launcher.rpc"]},
                            fds.rpc, {
    clock = timing.now,
    idle_timeout = cfg.idle_timeout or 30,
    -- This server runs in a worker: eval defaults to right here, and
    -- target="main" goes over the rings.
    eval_target = "worker",
    eval_forward = forwarder,
    ---@param kind string event name
    ---@param detail any stringified onto the line
    ---@return nil
    on_event = function(kind, detail)
        if kind == "command" or kind == "reply" or kind == "reject" then
            say(("EV %s %s"):format(kind, tostring(detail or "")))
        end
    end,
    dispatch = {
        ---@return table reply what this worker reports about itself
        attest = function()
            return {result = {state = "serving", host = "worker",
                              build = cfg.build_id, port = cfg.port,
                              sdk = cfg.sdk_base,
                              forwards = forwarder ~= nil}}
        end,
    }})

say("READY")

-- ----------------------------------------------------------- the loop
-- Step the server, then sleep. The sleep is a real one through the SDK, so
-- an idle worker costs no CPU; love.timer.sleep does not exist here.
local idle_sleep = cfg.idle_sleep or 0.005
local stop_reason = "stopped"
while true do
    local command = ctl:peek()
    if command == "stop" then ctl:pop() break end

    local ok_step, event = pcall(server.step, server)
    if not ok_step then
        stop_reason = "step raised: " .. tostring(event)
        break
    end
    if type(event) == "string" and event:find("^accept:") then
        -- A listener that keeps failing is not recoverable from in here;
        -- main owns rebinding, so report and stop rather than spin.
        stop_reason = "listener error: " .. event
        break
    end
    if event == "idle" or event == "waiting" then
        timing.sleep(idle_sleep)
    end
end

-- Release everything owned here. A leaked listener holds its port until
-- the process restarts; a lost RPC must not trigger a title exit.
---@return nil
pcall(function() services.close_server(server, stop_reason) end)
---@return nil
pcall(function() services.unbind(adapter, {fds.rpc}) end)
say("STOPPED " .. stop_reason)
