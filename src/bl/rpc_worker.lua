-- The RPC server, running in its own love.thread VM.
--
-- This is a THREAD PROGRAM, not a module: love.thread.newThread runs this
-- file top to bottom in a fresh Lua state. It must therefore assume
-- nothing - no package.path into the save, no BL, no love.graphics, no
-- love.timer - and build what it needs through bl.worker.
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
local ctl = love.thread.getChannel("bl_rpc_ctl")
local status = love.thread.getChannel("bl_rpc_status")

local function say(message) status:push(tostring(message)) end
local function fatal(message) say("FATAL " .. tostring(message)) end

-- Load the bootstrap first; it is the only module read by hand.
local function read_module(name)
    local src = love.filesystem.read(name)
    if type(src) ~= "string" or #src == 0 then return nil end
    return src
end

local ok_boot, worker = pcall(function()
    local src = read_module("bl/worker.lua")
    assert(src, "cannot read bl/worker.lua")
    local mod = assert(loadstring(src, "@worker/bl/worker.lua"))()
    package.loaded["bl.worker"] = mod
    return mod
end)
if not ok_boot then fatal("bootstrap: " .. tostring(worker)) return end

-- ------------------------------------------------------------- configure
local cfg, why = worker.receive_config(ctl,
    {"sdk_base", "off", "port", "build_id",
     "eval_request", "eval_reply", "ring_capacity", "timer_hz"})
if not cfg then fatal("config: " .. tostring(why)) return end
say(("config port=%d sdk=0x%x"):format(cfg.port, cfg.sdk_base))

-- ----------------------------------------------------------- bridge up
local ffi_ok, ffi = pcall(require, "ffi")
if not (ffi_ok and type(ffi) == "table" and ffi.cast) then
    fatal("no ffi module in this worker state") return
end

local mods, mod_why = worker.load_modules(read_module, {
    {"bl/jffi.lua", "bl.jffi"},
    {"bl/ffi_call.lua", "bl.ffi_call"},
    {"bl/socket_types.lua", "bl.socket_types"},
    {"bl/socket.lua", "bl.socket"},
    {"bl/json.lua", "bl.json"},
    {"bl/shm.lua", "bl.shm"},
    {"bl/xthread.lua", "bl.xthread"},
    {"bl/sync.lua", "bl.sync"},
    {"bl/services.lua", "bl.services"},
    {"bl/evalbridge.lua", "bl.evalbridge"},
    {"bl/rpc.lua", "bl.rpc"},
})
if not mods then fatal("modules: " .. tostring(mod_why)) return end

local info = {sdk_base = cfg.sdk_base, version = cfg.version or "1.0.1o-FULL",
              off = assert(loadstring(cfg.off, "@worker/off"))()}
local victim = love.filesystem.getInfo
worker.install_shims{love = love, victim = victim, ffi = ffi, info = info,
                     build_id = cfg.build_id,
                     setglobal = function(k, v) rawset(_G, k, v) end}
say("phase:modules-loaded")

local ffi_call = mods["bl.ffi_call"]
local function call(target, args)
    return ffi_call.gp_invoke(ffi, victim, info, target, args or {})
end

-- The clock and the sleep, since love.timer does not exist here. Binding
-- this also proves the bridge works in THIS VM before anything depends on
-- it: the gadgets are byte-gated and the timer must actually advance.
-- The timer frequency is measured by main and passed in: it differs
-- between consoles (19.2 MHz on Switch 1, 31.25 MHz here) and a wrong
-- value silently scales every timeout this worker enforces.
local timing, timing_why = worker.timing(ffi, call, cfg.sdk_base, cfg.timer_hz)
if not timing then fatal("timing: " .. tostring(timing_why)) return end
say(("bridge ok: generic timer advances through this VM at %.4f MHz")
    :format(cfg.timer_hz / 1e6))

-- --------------------------------------------------------- eval bridge
-- Rings into and out of the main thread, for target="main" evals only.
-- Main allocated them; this VM attaches by address, since love.thread
-- threads share one address space.
local shm, xthread, sync = mods["bl.shm"], mods["bl.xthread"], mods["bl.sync"]
local evalbridge = mods["bl.evalbridge"]

local forwarder
do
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
        local req = shm.attach(ffi, cfg.eval_request,
                               xthread.OVERHEAD + cfg.ring_capacity)
        local rep = shm.attach(ffi, cfg.eval_reply,
                               xthread.OVERHEAD + cfg.ring_capacity)
        local tx = xthread.producer(ffi, req, deps)
        local rx = xthread.consumer(ffi, rep, deps)
        if tx and rx then
            forwarder = evalbridge.forwarder{requests = tx, replies = rx,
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
local services = mods["bl.services"]
local adapter = services.adapter{socket = mods["bl.socket"], ffi = ffi,
                                 victim = victim, info = info,
                                 dispatch = ffi_call.gp_invoke,
                                 initialized = true, ip = cfg.ip}
local fds, bind_why = services.bind(adapter, {{name = "rpc", port = cfg.port}})
if not fds then fatal(tostring(bind_why)) return end
say(("listening on %s:%d"):format(tostring(cfg.ip), cfg.port))

-- An OS relaunch must not cut a connection whose reply is still unsent.
-- Main owns relaunching but cannot see this socket, so it arms the worker
-- over the control channel and the worker reports when a reply has
-- actually gone out.
local relaunch_armed = false

local server = services.rpc({io = adapter:transport(), rpc = mods["bl.rpc"]},
                            fds.rpc, {
    clock = timing.now,
    idle_timeout = cfg.idle_timeout or 30,
    -- This server runs in a worker: eval defaults to right here, and
    -- target="main" goes over the rings.
    eval_target = "worker",
    eval_forward = forwarder,
    on_event = function(kind)
        if relaunch_armed and kind == "reply" then
            relaunch_armed = false
            say("RELAUNCH-ACK")
        end
    end,
    dispatch = {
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
    if command == "relaunch_arm" then ctl:pop() relaunch_armed = true end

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
-- the process genuinely restarts, which is the difference between a
-- restartable worker and a console that needs a relaunch.
pcall(function() services.close_server(server, stop_reason) end)
pcall(function() services.unbind(adapter, {fds.rpc}) end)
say("STOPPED " .. stop_reason)
