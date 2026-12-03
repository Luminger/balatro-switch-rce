-- Worker-thread bootstrap: everything a service worker needs before it can
-- do anything useful, in one tested place.
--
-- A worker VM is not a small main state. It has no love.graphics, no
-- love.timer, no package.path pointing at the save, no launcher table, and no resolved
-- image. Each worker experiment rebuilt all of that inline, by hand, which
-- is how the worker paths stayed untestable and drifted apart.
--
-- Everything here is injected, so the whole bootstrap runs offline against
-- fakes. Only love.thread itself stays hardware-only.
--
-- THE VICTIM SHIM. The native-call bridge redirects a lua_CFunction's
-- GCfunc pointer before dispatch, so the victim's body never executes - it
-- only has to BE a C function. Main uses love.graphics.present; a worker
-- has no graphics, so love.filesystem.getInfo serves identically. Code
-- that reaches for love.graphics.present (the fs service chain does) gets
-- a love.graphics table whose present IS that same C function.
local M = {}

---@class launcher.worker.gadget
---@field offset integer bytes from sdk_base to the gadget
---@field bytes string lowercase hex the byte gate must find there

-- Gadgets a worker needs, byte-gated before use like every other native
-- entry point here.
---@type launcher.worker.gadget
M.TICK = {offset = 1274432, bytes = "20e03bd5c0035fd6"} -- ARM generic timer
---@type launcher.worker.gadget
M.SLEEP = {offset = 1274112, bytes = "b0cf1214"}        -- nn::os::SleepThread

-- Read a set of modules out of the save and register them.
--
-- A worker cannot require() launcher.* - its package.path does not include the
-- save - so sources are read and loaded explicitly. read(name) returns the
-- source or nil.
---@param read fun(file: string): string? reads one module's source
---@param names string[][] {file, module name} pairs, registered in order
---@param loaded table? registry to populate; package.loaded by default
---@return table? mods module name to the value its chunk returned
---@return string? reason
function M.load_modules(read, names, loaded)
    loaded = loaded or package.loaded
    local mods = {}
    for _, entry in ipairs(names) do
        local file, modname = entry[1], entry[2]
        local src = read(file)
        if type(src) ~= "string" or #src == 0 then
            return nil, "cannot read " .. file
        end
        local chunk, err = loadstring(src, "@worker/" .. file)
        if not chunk then return nil, file .. ": " .. tostring(err) end
        local ok, mod = pcall(chunk)
        if not ok then return nil, file .. ": " .. tostring(mod) end
        if mod == nil then mod = true end
        loaded[modname] = mod
        mods[modname] = mod
    end
    return mods
end

-- Verify a gadget's bytes before anything calls it.
---@param ffi table
---@param address integer where the gadget is expected to be
---@param want_hex string lowercase hex the leading bytes must spell
---@return boolean? ok
---@return string? reason
function M.gate(ffi, address, want_hex)
    local p = ffi.cast("const uint8_t *", ffi.cast("uintptr_t", address))
    -- Collected byte by byte, then concatenated in place: the name holds
    -- the parts and then the hex they spell.
    ---@type any
    local got = {}
    for i = 0, (#want_hex / 2) - 1 do got[#got + 1] = ("%02x"):format(tonumber(p[i])) end
    got = table.concat(got)
    if got ~= want_hex then
        return nil, ("byte gate failed: %s, expected %s"):format(got, want_hex)
    end
    return true
end

-- Worker VMs must receive the resolved image's gadget encodings as well as
-- its offsets. Profiles can replace the shared signatures (notably GC's
-- thunk_ptr); dropping them makes preflight compare against another title.
---@param signatures table? resolved signature map
---@return string source Lua chunk returning an equivalent signature map
function M.serialize_signatures(signatures)
    local entries = {}
    for key, encodings in pairs(signatures or {}) do
        assert(type(key) == "string", "non-string signature key")
        assert(type(encodings) == "table", "signature encodings must be a table")
        local values = {}
        for i, encoding in ipairs(encodings) do
            assert(type(encoding) == "string", "signature encoding must be a string")
            values[#values + 1] = ("[%d]=%q"):format(i, encoding)
        end
        entries[#entries + 1] = ("[%q]={%s}"):format(key, table.concat(values, ","))
    end
    return "return {" .. table.concat(entries, ",") .. "}"
end

-- Install the shims the launcher's modules expect to find in a main state.
--
-- Returns the victim function. The caller passes in its own love table, so
-- this is testable and so a worker cannot accidentally depend on the real
-- one being present.
---@class launcher.worker.env
---@field love table the worker's own love table, shimmed in place
---@field victim function a C function whose GCfunc pointer the bridge redirects
---@field info table resolved image
---@field ffi table? the worker's ffi module, exposed on the launcher table
---@field build_id string? what this worker reports as its fingerprint
---@field timer_hz number? the timer frequency main measured, published as-is
---@field setglobal fun(name: string, value: any) installs a global in this VM
---@field loaded table? registry to shim into; package.loaded by default

---@class launcher.worker.launcher
---@field state string "serving", the same word a main-thread launcher reports
---@field ffi table? the worker's ffi module
---@field info table resolved image
---@field log table build_id only: a worker has no real log

---@param env launcher.worker.env
---@return launcher.worker.launcher launcher the table exposed as __LAUNCHER
function M.install_shims(env)
    local love_tbl = assert(env.love, "no love table")
    local victim = assert(env.victim, "no C victim function")
    local info = assert(env.info, "no resolved image info")
    -- A victim only needs to BE a C function; the bridge replaces its
    -- GCfunc pointer before dispatch, so its body never runs.
    love_tbl.graphics = love_tbl.graphics or {}
    love_tbl.graphics.present = victim
    -- Same name as the main thread exposes, so a chunk never has to ask
    -- which state it landed in. The table is smaller here: no console, no
    -- real log, no package.path into the save.
    -- The native-call surface, under the same name main publishes. A
    -- worker has always been able to make native calls - its socket I/O is
    -- nothing else - but the surface was not published here, so anything
    -- staged into a worker had to rebuild it and guess the victim. A
    -- service session, frames and threads all work from this thread; the
    -- only difference from main is which function lends its GCfunc.
    local native_call = require("launcher.native_call")
    local call = {
        ---@param ret string
        ---@param args string[]
        ---@param address integer
        ---@return fun(...): any fn
        ---@return launcher.native_call.plan plan the compiled signature
        declare = function(ret, args, address)
            return native_call.declare(env.ffi, victim, info, ret, args, address)
        end,
        ---@param target integer
        ---@param args integer[]
        ---@return table? result
        ---@return string? reason
        invoke = function(target, args)
            return native_call.gp_invoke(env.ffi, victim, info, target, args)
        end,
        victim = victim,
        raw = env.ffi,
    }
    -- The timer frequency main measured. It differs between consoles, so
    -- anything in this state that needs it must use the measured value
    -- rather than measure again against whatever clock a worker happens to
    -- have - which is how a timing run gets silently rescaled.
    local launcher = {state = "serving", ffi = env.ffi, info = info, call = call,
                      timer_hz = env.timer_hz,
                      log = {build_id = env.build_id or "worker"}}
    env.setglobal("__LAUNCHER", launcher)
    local loaded = env.loaded or package.loaded
    -- The REAL log module, because it is now safe here: a state that does
    -- not own the console hands its lines to the state that does and writes
    -- no files, so the save keeps exactly one writer.
    --
    -- Worker events use the same severity methods and console sink as main.
    loaded["launcher.log"] = require("launcher.log")
    loaded["launcher.fingerprint"] = {
        ---@return string build_id
        compute = function() return env.build_id or "worker" end}
    return launcher
end

-- Measure the generic timer's frequency.
--
-- This MUST be measured, not assumed. Switch 1 runs the timer at 19.2 MHz
-- and this Switch 2 console runs it at 31.25 MHz, so a hardcoded constant
-- silently scales every timeout in the worker: a 4 second deadline fired
-- at 2.5 seconds before this was measured.
--
-- Only a thread with a reference clock can do this, which means main.
-- The result is passed to the worker in its config.
---@param ffi table
---@param call fun(target: integer, args: table): table? native call, returning {raw=...}
---@param sdk_base integer
---@param now fun(): number reference clock, in seconds
---@param seconds number? measurement window; 0.25 by default
---@return number? hz measured ticks per second
---@return string? reason
function M.measure_hz(ffi, call, sdk_base, now, seconds, info)
    seconds = seconds or 0.25
    local tick_offset = info and info.off and info.off.system_tick or M.TICK.offset
    -- Gate the gadget BEFORE executing it. Measuring used to jump
    -- straight to the address, so a base that was not this image - a
    -- stubbed one in the offline harness, or an unprofiled build on
    -- hardware - executed whatever happened to be there. That is a crash,
    -- not an error, and pcall does not catch it.
    local ok, why = M.gate(ffi, sdk_base + tick_offset, M.TICK.bytes)
    if not ok then return nil, "tick gadget: " .. tostring(why) end
    local t0 = now()
    local c0, dispatch_why = call(sdk_base + tick_offset, {})
    if not c0 then return nil, "tick dispatch failed: " .. tostring(dispatch_why) end
    -- Bounded: a clock that does not advance would otherwise spin here
    -- forever, on the thread that also draws.
    local spins = 0
    while now() - t0 < seconds do
        spins = spins + 1
        if spins > 50000000 then return nil, "reference clock did not advance" end
    end
    local elapsed = now() - t0
    local c1
    c1, dispatch_why = call(sdk_base + tick_offset, {})
    if not c1 then return nil, "tick dispatch failed: " .. tostring(dispatch_why) end
    local t1, t0_ticks = tonumber(c1.raw), tonumber(c0.raw)
    -- The guard below reads as if it handles an unreadable tick, but the
    -- subtraction happened first, so it never got the chance.
    if not (t1 and t0_ticks) then return nil, "tick is unreadable" end
    local delta = t1 - t0_ticks
    if not (delta > 0 and elapsed > 0) then
        return nil, "timer did not advance"
    end
    return delta / elapsed
end

-- Bind the clock and the sleep a worker needs, since love.timer is absent.
--
-- call(target, args) performs a native call. hz is the measured timer
-- frequency; a worker has no reference clock of its own, so it is given
-- one rather than guessing. Returns {now=fn, sleep=fn, ticks=fn, hz=n}.
---@class launcher.worker.timing
---@field now fun(): number seconds since bootstrap
---@field sleep fun(seconds: number) blocks this thread, costing no CPU
---@field ticks fun(): number raw generic-timer ticks
---@field hz number the measured frequency it was bound with

---@param ffi table
---@param call fun(target: integer, args: table): table? native call, returning {raw=...}
---@param sdk_base integer
---@param hz number measured by main; a worker has no reference clock
---@return launcher.worker.timing? timing
---@return string? reason
function M.timing(ffi, call, sdk_base, hz, info)
    local off = info and info.off or {}
    local tick_offset = off.system_tick or M.TICK.offset
    local sleep_offset = off.thread_sleep or M.SLEEP.offset
    local sleep_bytes = info and info.signatures and info.signatures.thread_sleep
        and info.signatures.thread_sleep[1] or M.SLEEP.bytes
    local ok, why = M.gate(ffi, sdk_base + tick_offset, M.TICK.bytes)
    if not ok then return nil, "tick gadget: " .. tostring(why) end
    ok, why = M.gate(ffi, sdk_base + sleep_offset, sleep_bytes)
    if not ok then return nil, "sleep gadget: " .. tostring(why) end
    if not (type(hz) == "number" and hz > 0) then
        return nil, "no measured timer frequency"
    end

    local first, dispatch_why = call(sdk_base + tick_offset, {})
    if not first then return nil, "tick dispatch failed: " .. tostring(dispatch_why) end
    local second
    second, dispatch_why = call(sdk_base + tick_offset, {})
    -- The first dispatch is checked and the second was not, so a failed
    -- second tick indexed nil instead of reporting.
    if not second then return nil, "tick dispatch failed: " .. tostring(dispatch_why) end
    local a, b = tonumber(first.raw), tonumber(second.raw)
    if not (a and b and a > 0 and b > a) then
        return nil, ("tick not monotonic: %s %s"):format(tostring(a), tostring(b))
    end
    local base = a
    return {
        -- Seconds since bootstrap, as love.timer.getTime would give.
        ---@return number
        now = function()
            local t = call(sdk_base + tick_offset, {})
            if not t then return 0 end
            local ticks = tonumber(t.raw)
            if not ticks then return 0 end
            return (ticks - base) / hz
        end,
        -- A real sleep, so an idle worker costs no CPU. love.timer.sleep
        -- does not exist here.
        ---@param seconds number
        ---@return nil
        sleep = function(seconds)
            call(sdk_base + sleep_offset, {math.floor(seconds * 1e9)})
        end,
        ---@return number ticks 0 when the dispatch failed
        ticks = function()
            local t = call(sdk_base + tick_offset, {})
            return t and tonumber(t.raw) or 0
        end,
        hz = hz,
    }
end

-- Pull the worker's configuration off a channel.
--
-- Config crosses once at spawn and is not a timing path, so a channel is
-- the right tool: it is the only thing available before shared memory
-- addresses are known. Returns the config table or nil plus a reason.
--
-- The protocol is a flat sequence of key/value pushes terminated by "go",
-- because this port's Thread:start() forwards no varargs into the chunk.
---@param channel love.Channel the worker's control channel
---@param required string[]? keys that must have arrived before "go"
---@param limit integer? pushes to read before giving up; 512 by default
---@return table? cfg
---@return string? reason
function M.receive_config(channel, required, limit)
    local cfg = {}
    for _ = 1, (limit or 512) do
        local key = channel:pop()
        if key == nil then return nil, "config channel closed before \"go\"" end
        if key == "go" then
            for _, name in ipairs(required or {}) do
                if cfg[name] == nil then
                    return nil, "incomplete config: missing " .. name
                end
            end
            return cfg
        end
        cfg[key] = channel:pop()
    end
    return nil, "config did not terminate"
end

return M
