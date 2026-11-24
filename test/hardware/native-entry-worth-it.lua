-- HARDWARE TEST, not part of the launcher. Push with eval target "main".
--
-- Decides whether the stack-slot entry is worth adopting, by running the
-- REAL full-ABI chain through it and comparing against the shipped one.
-- Everything above the patched seam - construct, the fiber/ctx chain, the
-- capture, result decoding - is the shipped code, unmodified.
--
-- The runner substitutes @@PHASE@@ with "equality", "timing" or "soak".
-- (A global cannot carry it: an eval chunk runs in a sandboxed environment
-- that reads through to _G but does not write into it.) Each
-- phase is deliberately small: a main-target eval holds the main thread, so
-- a long one gets aborted, and an aborted chunk cannot restore anything.
--
-- THIS CHUNK MUTATES NO LAUNCHER STATE. An earlier version set the global
-- GC policy to show the shipped path refusing a call while the collector
-- ran; the chunk was aborted before restoring it and every later service
-- rebind failed with that refusal. The necessity of the stop is visible in
-- gc_enter's own code and in the timing delta below, neither of which
-- requires flipping a process-wide switch on a live console.
local phase = "@@PHASE@@"
local out = {}
local function say(...) out[#out + 1] = table.concat({...}, "") end

local launcher = rawget(_G, "__BL") or rawget(_G, "__LAUNCHER")
if not (launcher and launcher.info) then return "no resolved image" end
local info = launcher.info
if info.version ~= "1.0.1o-FULL" then
    return "this test pins 1.0.1o offsets; image is " .. tostring(info.version)
end
local ffi, sdk = love.ffi.raw, info.sdk_base

local function want(name)
    for _, prefix in ipairs({"bl.", "launcher."}) do
        local ok, mod = pcall(require, prefix .. name)
        if ok and type(mod) == "table" then return mod end
    end
end
local jank = want("jffi") or want("jank_ffi")
if not jank then return "could not reach the bridge module" end

local E = sdk + 0x193914
do
    local expect = "001c40f9080040f9032140f960001fd6"
    local p = ffi.cast("const uint8_t*", ffi.cast("uintptr_t", E))
    local got = {}
    for i = 0, 15 do got[#got + 1] = ("%02x"):format(p[i]) end
    if table.concat(got) ~= expect then return "entry gadget gate FAILED" end
end

-- A real target: memcpy(dst, src, n) - three GP arguments and a pointer
-- return, so the whole marshalling path is exercised.
local memcpy = love.ffi.declare("void *", {"void *", "void *", "uint64_t"},
                                sdk + info.off.memcpy)
if not memcpy then return "could not declare memcpy" end
local src, dst = ffi.new("uint8_t[16]"), ffi.new("uint8_t[16]")
local dst_addr = tonumber(ffi.cast("uintptr_t", dst))
local function load_src(seed)
    for i = 0, 15 do src[i] = (seed + i) % 251; dst[i] = 0 end
end
local function copied(seed)
    for i = 0, 15 do if dst[i] ~= (seed + i) % 251 then return false end end
    return true
end
local function call_ok(seed)
    load_src(seed)
    local r = memcpy(dst, src, 16)
    return r ~= nil and copied(seed)
        and tonumber(ffi.cast("uintptr_t", r)) == dst_addr
end

-- ------------------------------------------------- the replacement seam
local victim = love.graphics.present
local gcfunc = tonumber(tostring(victim):match("0x(%x+)"), 16)
local func_slot = ffi.cast("uint64_t*", ffi.cast("uintptr_t", gcfunc + 0x28))
local saved_f = func_slot[0]
-- E reads [stack+0] only to fetch [+0x40], so that block is ours and
-- separate: native_call's own ctrl layout is never touched.
local hop = ffi.new("uint64_t[16]")
local hop_addr = tonumber(ffi.cast("uintptr_t", hop))
local co = coroutine.create(function()
    while true do victim(); coroutine.yield() end
end)
if not coroutine.resume(co) then return "the coroutine refused to start" end
local L = tonumber(tostring(co):match("0x(%x+)"), 16)
local E_word = ffi.cast("uint64_t", ffi.cast("uintptr_t", E))
local hop_word = ffi.cast("uint64_t", ffi.cast("uintptr_t", hop_addr))
local stack_ptr = ffi.cast("uint64_t*", ffi.cast("uintptr_t", L + 0x38))

local stock = jank.call_ptr
---@return table? result
---@return string? reason
local function slot_call_ptr(_ffi, _victim, thunk, ctrl)
    local stack = tonumber(stack_ptr[0])
    ffi.cast("uint64_t*", ffi.cast("uintptr_t", hop_addr + 0x40))[0] =
        ffi.cast("uint64_t", ffi.cast("uintptr_t", thunk))
    local slot0 = ffi.cast("uint64_t*", ffi.cast("uintptr_t", stack))
    local slot3 = ffi.cast("uint64_t*", ffi.cast("uintptr_t", stack + 0x18))
    local ctrl_word = ffi.cast("uint64_t", ffi.cast("uintptr_t", ctrl.addr))
    -- No collector handling of any kind. No allocation below this line.
    slot0[0], slot3[0] = hop_word, ctrl_word
    func_slot[0] = E_word
    local ok, err = coroutine.resume(co)
    func_slot[0] = saved_f
    if not ok then return nil, "resume failed: " .. tostring(err) end
    return { ret = 0, L = L }
end

-- Patch for the shortest possible window, and always put it back.
---@param f function
---@param ... any
---@return any
local function with_slot_entry(f, ...)
    jank.call_ptr = slot_call_ptr
    local ok, a, b = pcall(f, ...)
    jank.call_ptr = stock
    func_slot[0] = saved_f
    if not ok then return nil, tostring(a) end
    return a, b
end

if phase == "equality" then
    local stock_ok = call_ok(7)
    local slot_ok = with_slot_entry(call_ok, 19)
    say(("equality: shipped=%s stack-slot=%s  SAME ANSWER=%s")
        :format(tostring(stock_ok), tostring(slot_ok),
                tostring(stock_ok == true and slot_ok == true)))

elseif phase == "timing" then
    local N = 50
    local function bench()
        local t0 = love.timer.getTime()
        local bad = 0
        for i = 1, N do if not call_ok(i % 97) then bad = bad + 1 end end
        return (love.timer.getTime() - t0) * 1e6 / N, bad
    end
    local su, sbad = bench()
    local lu, lbad = with_slot_entry(bench)
    say(("timing over %d calls each:"):format(N))
    say(("  shipped path    %7.1f us/call  failures=%d"):format(su, sbad))
    say(("  stack-slot path %7.1f us/call  failures=%s"):format(lu, tostring(lbad)))
    say(("  delta %+.1f us/call (%.0f%%)"):format(lu - su, (lu / su - 1) * 100))

elseif phase == "soak" then
    local N = 100
    local function soak()
        local bad = 0
        for i = 1, N do
            local churn = {}
            for k = 1, 20 do churn[k] = {k} end
            churn = nil
            if i % 5 == 0 then collectgarbage("step") end
            if not call_ok(i % 97) then bad = bad + 1 end
        end
        return bad
    end
    local bad = with_slot_entry(soak)
    say(("soak: %d/%d calls correct with the collector running (isrunning=%s)")
        :format(N - (tonumber(bad) or N), N, tostring(collectgarbage("isrunning"))))
end

say(("restored: call_ptr=%s  victim=%s  policy=%s"):format(
    tostring(jank.call_ptr == stock),
    tostring(("%016x"):format(tonumber(func_slot[0]))
             ~= ("%016x"):format(tonumber(E_word))),
    tostring(jank.gc_policy and jank.gc_policy())))
return table.concat(out, "\n")
