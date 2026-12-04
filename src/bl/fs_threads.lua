-- fs_threads.lua — raw worker threads for the wave engine.
-- Port of CivSwitchFS src/core/threads.js + the frame machinery of
-- wave/orchestration.js (buildRawFrame/createRawWorker/executeWave), with the
-- ROP layer ELIMINATED: this LuaJIT runtime calls native functions directly
-- (main thread via love.ffi.declare; workers via gadget chains built from the
-- launcher's own byte-verified gadgets — bl/ffi_call.lua's ctx_restore /
-- fiber_capture / fiber_pop_gp — which set every AAPCS64 argument register
-- and SP from memory, exactly what CivSwitch's gadgets did).
--
-- WORKER CHAIN GEOMETRY (all offsets verified against the gadget bytes the
-- launcher already pins in bl/offsets.lua):
--   entry: svcCreateThread(entry=ctx_restore, arg=ctx)  [x0=ctx on entry]
--   ctx_restore loads x0..x7/x18..x29/x30/d0..d31/SP from the ctx block
--   (map per bl.ffi_call.M.CTX: X(n)=8n, SP=+0xf8, LR=+0x100) and rets to
--   LR = fiber_capture. Before that it set x0..x7 = args of call 0,
--   x19 = result slot 0, x21/x22 = target 0 (both, so either capture
--   variant works), SP = B0 (16-aligned), x29 = B0.
--   fiber_capture(i):  blr x22|x21; str x0,[x19+0x10]; pop {x20,x19,[sp+0x20],
--     x22,x21,[sp+0x10], x29,x30,[sp],#0x30}; ret -> x30
--   fiber_pop_gp:      pop x0..x7,[sp]; x2,x3..; x29,x30,[sp,#0x40..0x48];
--     sp+=0x50; ret -> x30 = fiber_capture(i+1)
--   Blocks of 0x80 bytes, B_i = B0 + i*0x80:
--     +0x00 x29 junk        +0x08 x30-after-capture(i) = pop_gp
--     +0x10 x22 = target(i+1)   +0x18 x21 = target(i+1)
--     +0x20 x20 junk        +0x28 x19 = result slot(i+1)-0x10
--     +0x30..+0x68 args 0..7 of call(i+1)
--     +0x70 x29 junk        +0x78 x30 = capture (entering call i+1)
--   The LAST block's +0x08 = ExitThread thunk (thread ends after final call).
--   Callees push below B_i, i.e. into already-consumed blocks / the spare
--   buffer below the ctx (≥ 0x1D000 bytes of headroom by construction).
--
-- The known trap is respected: threads are created with the RAW
-- svcCreateThread thunk only (nn::os::CreateThread hung in the CivSwitch
-- lineage; this launcher creates no threads of its own to disprove that).
local mem = require("bl.fs_mem")

local M = { FRAME_SENTINEL_HI = 0xBADC0FFE, FRAME_SENTINEL_LO = 0xE0DDF00D,
            WORKER_BUF_SIZE = 0x20000, CTX_OFF = 0x1D000 }

local CTX = { X = function(n) return 8 * n end, SP = 0xf8, LR = 0x100, SIZE = 0x210 }

-- ------------------------------------------------------------ native surface

-- Build the main-thread syscall surface S from the payload's resolved SDK map.
-- love.ffi is installed by bl/app.lua (bl/call.lua install()); each fn is a
-- plain Lua closure backed by the byte-gated gadget chain.
function M.build_surface(loveffi, abs)
    -- tonumber() on every return: declared uint64_t returns are CDATA and
    -- cdata equality (transport ~= 0 etc.) is BROKEN on this LuaJIT build
    -- (bl/ffi_call.lua defect 2). All our syscall results are < 2^53
    -- (results, handles, small codes; ticks stay < 2^53 for centuries at
    -- 31.25 MHz), so tonumber is exact and comparisons become plain numbers.
    local function dec(ret, args, addr)
        local fn = loveffi.declare(ret, args, addr)
        return function(...)
            return tonumber(fn(...))
        end
    end
    local S = {}
    S.abs = abs
    S.send = dec("uint64_t", { "uint32_t", "void*", "uint64_t" }, abs.ipc_dispatcher)
    S.close = dec("uint64_t", { "uint32_t" }, abs.close_handle)
    S.sleep = dec("uint64_t", { "int64_t" }, abs.sleep_thread)
    S.tick = dec("uint64_t", {}, abs.get_tick)
    S.wait_address = dec("uint64_t",
        { "void*", "int32_t", "int32_t", "int64_t" }, abs.wait_address)
    S.signal_address = dec("uint64_t",
        { "void*", "int32_t", "int32_t", "int32_t" }, abs.signal_address)
    S.wait_sync = dec("uint64_t",
        { "void*", "void*", "int32_t", "int64_t" }, abs.wait_sync)
    S.get_prio = dec("uint64_t", { "void*", "uint32_t" }, abs.get_prio)
    S.get_core_mask = dec("uint64_t",
        { "void*", "void*", "uint32_t" }, abs.get_core_mask)
    S.set_core_mask = dec("uint64_t",
        { "uint32_t", "int32_t", "uint64_t" }, abs.set_core_mask)
    S.connect_named_port = dec("uint64_t", { "void*", "void*" },
        abs.connect_named_port)
    S.create_thread = dec("uint64_t",
        { "void*", "void*", "void*", "void*", "uint32_t", "uint32_t" },
        abs.create_thread)
    S.start_thread = dec("uint64_t", { "uint32_t" }, abs.start_thread)
    return S
end

-- ------------------------------------------------------------- step builders
-- Same shapes as orchestration.js:54-60; SETB uses memcpy from a value pool
-- (the sdk memset was never pinned; memcpy is byte-gated already).

function M.WAIT(addr)   return { fn = "wait_address",  args = { addr, 0, 1, 5000000000 } } end
function M.SIGNAL(addr) return { fn = "signal_address", args = { addr, 1, 0, 0x7FFFFFFF } } end
function M.SLEEP(ns)    return { fn = "sleep_thread",  args = { ns } } end
function M.TICK()       return { fn = "get_tick",      args = {} } end
function M.SEND(pkt, handle)
                          return { fn = "ipc_dispatcher", args = { handle, pkt, 0x1000 } } end
function M.SETB(dst, val) return { fn = "memcpy",      args = { dst, 0, 1 }, setb = val } end
function M.MCPY(dst, src, len)
                          return { fn = "memcpy",       args = { dst, src, len } } end

-- --------------------------------------------------------------- frame build

-- Build one worker frame. plan: array of steps ({fn, args}).
-- G: gadget addresses {ctx_restore, fiber_capture, fiber_pop_gp, memcpy,
-- exit_thread, ipc_dispatcher, wait_address, signal_address, sleep_thread,
-- get_tick} (absolute). valuePool: 256-byte pool where [pool+v] holds byte v.
-- Returns {buf, ctx, B0, count, results, backups, plan}.
local function buildFrame(plan, G, valuePool)
    local count = #plan
    assert(count > 0 and count <= 64, "worker plan size outside frame bounds")
    local buf = mem.allocPage(M.WORKER_BUF_SIZE)
    local ctx = buf + M.CTX_OFF
    local B0 = ctx + CTX.SIZE + ((-(ctx + CTX.SIZE)) % 16)  -- align up 16
    assert(B0 - buf >= 0x1D000 and B0 + count * 0x80 <= buf + M.WORKER_BUF_SIZE,
        "worker frame exceeds its stack buffer")
    local results = buf + 0x100
    local function res(i) return results + (i - 1) * 8 end  -- i is 1-based
    local function block(i) return B0 + (i - 1) * 0x80 end   -- i is 1-based

    mem.fill(buf, 0, M.WORKER_BUF_SIZE)
    for i = 1, count do
        mem.wr64parts(res(i), M.FRAME_SENTINEL_HI, M.FRAME_SENTINEL_LO)
    end

    -- ctx: call 0 arguments + capture inputs.
    for j = 0, 7 do
        local a = plan[1].args[j + 1] or 0
        if plan[1].setb ~= nil and j == 1 then
            a = valuePool + plan[1].setb
        end
        mem.wr64(ctx + CTX.X(j), a)
    end
    -- The byte-gated capture gadget uses STR x0,[x19,#0x10].
    mem.wr64(ctx + CTX.X(19), res(1) - 0x10)
    mem.wr64(ctx + CTX.X(21), G[plan[1].fn])
    mem.wr64(ctx + CTX.X(22), G[plan[1].fn])
    mem.wr64(ctx + CTX.X(29), B0)
    mem.wr64(ctx + CTX.SP, B0)
    mem.wr64(ctx + CTX.LR, G.fiber_capture)

    -- blocks: B_i carries call(i+1)'s target/result/args and the wiring.
    for i = 1, count do
        local b = block(i)
        local nxt = plan[i + 1]
        mem.wr64(b + 0x00, 0)  -- x29 junk
        mem.wr64(b + 0x08, (i == count) and G.exit_thread or G.fiber_pop_gp)
        if nxt then
            mem.wr64(b + 0x10, G[nxt.fn])  -- x22 target(i+1)
            mem.wr64(b + 0x18, G[nxt.fn])  -- x21 target(i+1)
            mem.wr64(b + 0x20, 0)
            mem.wr64(b + 0x28, res(i + 1) - 0x10) -- x19 for [x19+0x10]
            for j = 0, 7 do
                local a = nxt.args[j + 1]
                if a == nil then a = 0 end
                if nxt.setb ~= nil and j == 1 then a = valuePool + nxt.setb end
                mem.wr64(b + 0x30 + 8 * j, a)
            end
        end
        mem.wr64(b + 0x70, 0)             -- x29 junk (pop window)
        mem.wr64(b + 0x78, G.fiber_capture)
    end

    -- Trigger-frame abort-guard wiring (orchestration.js:97-106): any MCPY
    -- whose dst is 0 patches its dst to the NEXT step's len argument slot.
    for i = 1, count - 1 do
        local st = plan[i]
        if st.fn == "memcpy" and st.args[1] == 0 then
            local dstSlot = (i == 1) and (ctx + CTX.X(0)) or
                (block(i - 1) + 0x30)
            local lenSlot = (i + 1 == 1) and (ctx + CTX.X(2)) or
                (block(i) + 0x30 + 16)
            mem.wr64(dstSlot, lenSlot)
        end
    end

    local backups = mem.allocPage(M.WORKER_BUF_SIZE)
    mem.copy(backups, buf, M.WORKER_BUF_SIZE)
    return { buf = buf, ctx = ctx, B0 = B0, count = count,
             results = results, backups = backups, plan = plan,
             res = res, block = block }
end
M.buildFrame = buildFrame

-- frameArgSlot (orchestration.js:65-77): address of arg j (0-based) of step
-- i (1-based), for between-wave patching.
function M.frameArgSlot(frame, i, j)
    if i == 1 then return frame.ctx + CTX.X(j) end
    return frame.block(i - 1) + 0x30 + 8 * j
end

-- Sentinel compare must be done on (hi, lo) halves: the full 64-bit sentinel
-- is not exactly representable in a double.
function M.readFrameResult(frame, i)
    return mem.rd64(frame.res(i))  -- hi, lo
end

function M.isSentinel(hi, lo)
    return hi == M.FRAME_SENTINEL_HI and lo == M.FRAME_SENTINEL_LO
end

function M.roleSendCode(frames, role, sendIndex)
    if not sendIndex or sendIndex < 0 then return nil end
    local hi, lo = M.readFrameResult(frames[role], sendIndex)
    if M.isSentinel(hi, lo) then return nil end
    return lo
end

-- -------------------------------------------------------- worker resources

function M.allocWorkerResources(count, valuePoolSize)
    local resources = {}
    for i = 1, count or 13 do
        resources[i] = {
            stack = mem.allocPage(M.WORKER_BUF_SIZE),
            handleBuf = mem.allocPage(0x20),
            waitBuf = mem.allocPage(0x40),
        }
    end
    return resources
end

-- createRawWorker (threads.js:169-198): the frame lives inside the same
-- buffer region the chain uses, so the thread's stackTop is the buffer end
-- and the ctx is passed as the thread argument.
function M.createRawWorker(S, frame, scheduling, reusable, G)
    local stackTop = reusable.stack + M.WORKER_BUF_SIZE
    mem.wr32(reusable.handleBuf, 0)
    local rc = tonumber(S.create_thread(reusable.handleBuf,
        G.ctx_restore, frame.ctx, stackTop,
        scheduling.priority, scheduling.core))
    if rc ~= 0 then
        return { handle = 0, rc = rc % 4294967296, started = false }
    end
    return { handle = mem.rd32(reusable.handleBuf), rc = 0, started = false }
end

function M.startRawWorker(S, worker)
    if not worker or worker.rc ~= 0 or worker.handle == 0 or worker.started then
        return 0xFFFFFFFF
    end
    local rc = tonumber(S.start_thread(worker.handle))
    if rc ~= 0 then
        worker.rc = rc % 4294967296
        return worker.rc
    end
    worker.started = true
    return 0
end

function M.waitRawThread(S, handle, timeoutNs, waitBuf)
    mem.wr32(waitBuf, 0)
    mem.wr32(waitBuf + 8, handle)
    local rc = tonumber(S.wait_sync(waitBuf, waitBuf + 8, 1, timeoutNs))
    return rc % 4294967296
end

function M.closeRawThread(S, handle)
    S.close(handle)
end

-- pinWorkerToCore (threads.js:40-48): single-core affinity mask.
function M.pinWorkerToCore(S, handle, core)
    local mask = 1
    for _ = 1, core do mask = mask * 2 end
    local rc = tonumber(S.set_core_mask(handle, core, mask))
    return rc % 4294967296
end

-- borrowThreadScheduling (threads.js:53-108), simplified to the CURRENT
-- thread's pseudo-handle (0xFFFF8000): the launcher main thread is a live
-- nn::os-managed thread (created by LÖVE), which is exactly the class of
-- thread CivSwitch borrowed from. Returns {priority (kernel units), core,
-- mask} or nil, reason.
function M.borrowThreadScheduling(S)
    local prioBuf = mem.allocPage(0x20)
    mem.wr32(prioBuf, 0)
    local rc = tonumber(S.get_prio(prioBuf, 0xFFFF8000))
    if rc ~= 0 then return nil, ("GetThreadPriority(self) rc=%s"):format(mem.hex32(rc)) end
    local prio = mem.rd32(prioBuf)
    if prio <= 0 or prio >= 64 then
        return nil, ("implausible priority %d"):format(prio)
    end
    local maskBuf = mem.allocPage(0x40)
    mem.wr32(maskBuf, 0xFFFFFFFF)
    mem.wr32(maskBuf + 4, 0xFFFFFFFF)
    mem.wr32(maskBuf + 8, 0)
    mem.wr32(maskBuf + 12, 0)
    local rc2 = tonumber(S.get_core_mask(maskBuf, maskBuf + 8, 0xFFFF8000))
    if rc2 ~= 0 then
        return nil, ("GetThreadCoreMask(self) rc=%s"):format(mem.hex32(rc2))
    end
    local idealCore = mem.rd32(maskBuf)
    local mask = mem.rd32(maskBuf + 8) + mem.rd32(maskBuf + 12) * 4294967296
    local useCore = idealCore
    if useCore == 0xFFFFFFFF or useCore > 7 then
        for bit = 0, 7 do
            if math.floor(mask / 2 ^ bit) % 2 == 1 then useCore = bit break end
        end
    end
    if mask <= 0 or useCore < 0 or useCore > 7 then
        return nil, "no usable core in borrowed mask"
    end
    return { priority = prio, core = useCore, mask = mask, handle = 0xFFFF8000 }
end

return M
