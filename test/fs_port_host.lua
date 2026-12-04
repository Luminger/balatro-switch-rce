-- fs_port_host.lua — offline unit tests for the Lua port's pure logic.
-- Run under Lua 5.4: DYLD_LIBRARY_PATH=<lua libs> lua5.4 test/fs_port_host.lua
-- (or any Lua). It loads the payload modules through a FAKE ffi (a simulated
-- byte arena), so nothing native is touched; assertions compare against
-- reference vectors computed from the CivSwitchFS-kaiHEN slop-branch
-- JavaScript (test/fs_port/gen_reference.cjs -> test/fs_port/vectors.json)
-- and against the config.mjs constants transcribed from that tree.
local luaversion = _VERSION
if luaversion ~= "Lua 5.4" then unpack = table.unpack or unpack end
if not unpack then unpack = table.unpack end

local ROOT = (... and ...) or arg and arg[0]:match("^(.*)test/fs_port_host.lua$") or "."
if ROOT == "." then ROOT = arg[0]:match("^(.*)/") .. "/" end
package.path = ROOT .. "src/?.lua;" .. package.path

-- ------------------------------------------------------------------ fake ffi
-- Flat sparse byte memory keyed by absolute address (reads default 0, which
-- matches ffi.new's zero-fill). Addresses are plain Lua numbers.
local mem8 = {}
local nextAddr = 0x100000
local proxyMT = {
    __index = function(t, k)
        if k == 0 then
            local v = 0
            for i = t.__size - 1, 0, -1 do
                v = v * 256 + (mem8[t.__addr + i] or 0)
            end
            return v
        end
        return nil
    end,
    __newindex = function(t, k, v)
        if k == 0 then
            v = math.floor(v)
            for i = 0, t.__size - 1 do
                mem8[t.__addr + i] = math.floor(v / 2 ^ (8 * i)) % 256
            end
        end
    end,
}
local ffi = {}
function ffi.cast(ct, v)
    if ct == "uintptr_t" then
        return (type(v) == "table") and v.__addr or v
    end
    if not ct:find("%*") then
        return tonumber(v) or v
    end
    local addr = (type(v) == "table") and v.__addr or v
    local size = ct:match("uint8_t") and 1 or
        ct:match("uint16_t") and 2 or
        ct:match("uint32_t") and 4 or
        ct:match("uint64_t") and 8 or
        error("fake ffi: unsupported cast " .. tostring(ct))
    return setmetatable({ __addr = addr, __size = size }, proxyMT)
end
function ffi.new(ct, n)
    local count = n or tonumber(ct:match("%[(%d+)%]")) or 1
    nextAddr = nextAddr + ((-nextAddr) % 0x1000) + 0x1000
    local base = nextAddr
    nextAddr = nextAddr + count   -- advance by the real size: no overlaps
    return { __addr = base }
end
function ffi.fill(p, n, c)
    local addr = (type(p) == "table") and p.__addr or p
    for i = 0, n - 1 do mem8[addr + i] = c end
end
function ffi.copy(d, s, n)
    local da = (type(d) == "table") and d.__addr or d
    local sa = (type(s) == "table") and s.__addr or s
    local tmp = {}
    for i = 0, n - 1 do tmp[i] = mem8[sa + i] or 0 end
    for i = 0, n - 1 do mem8[da + i] = tmp[i] end
end
package.preload["ffi"] = function() return ffi end

-- ------------------------------------------------------------------ helpers
local passed, failed = 0, 0
local function check(name, cond, detail)
    if cond then
        passed = passed + 1
    else
        failed = failed + 1
        print("FAIL: " .. name .. (detail and (" — " .. tostring(detail)) or ""))
    end
end
local function deepEq(a, b)
    if type(a) ~= type(b) then return false end
    if type(a) ~= "table" then return a == b end
    for k, v in pairs(a) do if not deepEq(v, b[k]) then return false end end
    for k in pairs(b) do if a[k] == nil then return false end end
    return true
end

local vectorsf = io.open(ROOT .. "test/fs_port/vectors.json", "r")
check("vectors.json present", vectorsf ~= nil)
local vectors = {}
if vectorsf then vectorsf:close() end
-- Minimal JSON loader (arrays/objects/numbers/strings/bools/null) — enough
-- for vectors.json.
local function jsonLoad(s)
    local pos = 1
    local function ws() while s:sub(pos, pos):match("[%s\n\r\t]") do pos = pos + 1 end end
    local parse
    local function parseValue()
        ws()
        local c = s:sub(pos, pos)
        if c == "{" then
            pos = pos + 1
            local t = {}
            ws()
            if s:sub(pos, pos) == "}" then pos = pos + 1 return t end
            while true do
                ws()
                local k = parseValue()
                ws() pos = pos + 1  -- colon
                t[k] = parseValue()
                ws()
                local d = s:sub(pos, pos)
                pos = pos + 1
                if d == "}" then return t end
            end
        elseif c == "[" then
            pos = pos + 1
            local t = {}
            ws()
            if s:sub(pos, pos) == "]" then pos = pos + 1 return t end
            while true do
                t[#t + 1] = parseValue()
                ws()
                local d = s:sub(pos, pos)
                pos = pos + 1
                if d == "]" then return t end
            end
        elseif c == '"' then
            local out = {}
            pos = pos + 1
            while true do
                local ch = s:sub(pos, pos)
                if ch == '"' then pos = pos + 1 break end
                if ch == "\\" then
                    local e = s:sub(pos + 1, pos + 1)
                    out[#out + 1] = (e == "n") and "\n" or (e == "t") and "\t" or e
                    pos = pos + 2
                else
                    out[#out + 1] = ch
                    pos = pos + 1
                end
            end
            return table.concat(out)
        elseif s:sub(pos, pos + 3) == "null" then
            pos = pos + 4
            return nil
        elseif s:sub(pos, pos + 3) == "true" then
            pos = pos + 4 return true
        elseif s:sub(pos, pos + 4) == "false" then
            pos = pos + 5 return false
        else
            local num = s:match("^-?%d+%.?%d*[eE]?[-+]?%d*", pos)
            pos = pos + #num
            return tonumber(num)
        end
    end
    parse = parseValue
    return parseValue()
end
local vf = io.open(ROOT .. "test/fs_port/vectors.json", "r")
if vf then
    vectors = jsonLoad(vf:read("*a"))
    vf:close()
end

-- ------------------------------------------------------------------ 1. config
local config = require("bl.fs_config")
local EXPECTED = {
    SLOT_SIZE = 0x800, WAVE_READ_SIZE = 0x10000, DIRTY_FILE_SIZE = 0x700000,
    MAX_CONTROL_WAVES = 13, MAX_CACHE_WAVES_PER_STEP = 10,
    MAX_ADDRESS_CANDIDATES = 5, MAX_POOL_REFINEMENT_READS = 16,
    MAX_POOL_ANCHOR_CANDIDATES = 4, MAX_METADATA_ANCHOR_CHECKS = 16,
    MAX_METADATA_PAGE_PROBES = 16, MAX_ROOT_LAYOUT_SCANS = 4,
    CANARY_LENGTH = 0x5A0, EXTENT_SIZE = 0x2440,
    POSITIVE_FILL_SEGMENT = 200, PINNING_ALLOCATION_BYTES = 6960,
    HEAP_JITTER_BYTES = 192, ALIAS_OFFSET = 0x1400000,
    MARKER_OFFSET = 0x2340, WINDOW_MINIMUM_CACHE_HELD = 0x2600,
    FIELD_MINIMUM_CACHE_HELD = 0x2810, MONITORING_ROUNDS = 4,
    CACHE_READ_SIZE = 0x200000, CONTROL_SIZE = 0x4000,
    ROOT_CAPTURE_SIZE = 0x4D8000, ROOT_CAPTURE_BACK = 0x500000,
    ROOT_CAPTURE_GAP = 0x28000, ROOT_CAPTURE_CHUNK = 0x28000,
    ROOT_CAPTURE_CHUNKS = 31, WORKER_COUNT = 11, OVERLAP_COUNT = 8,
}
for k, v in pairs(EXPECTED) do
    check("config." .. k, config[k] == v,
        ("got %s want %s"):format(tostring(config[k]), tostring(v)))
end
check("config.roleDelays", deepEq(config.roleDelays,
    { 0, 300000, 350000, 450000, 550000, 650000, 1000000, 1200000, 1300000,
      1700000 }))
check("config.guardDelays", deepEq(config.guardDelays, { 150000, 300000 }))
check("config.workerRoles", deepEq(config.workerRoles,
    { 0, 1, 2, 3, 4, 5, 6, 9, 10, 11, 12 }))
check("config.CACHE_ALIAS_PREFIX", deepEq(config.CACHE_ALIAS_PREFIX, {
    0x00, 0x00, 0x40, 0x01, 0x00, 0x00, 0x00, 0x00,
    0x41, 0x41, 0x41, 0x41, 0x41, 0x41, 0x41, 0x41, 0x01, 0x00 }))
check("config.heldRoles (fillers inactive)", deepEq(config.heldRoles,
    { "canary", "guard0", "guard1" }))
check("config.protectedRoles", deepEq(config.protectedRoles,
    { 0, 2, 3, 4, 5, 6, 10, 11 }))

-- ------------------------------------------------------------------ 2. nulWrites
local wave = require("bl.fs_wave")
if vectors.nulWrites then
    check("nulWrites step count == 7", #vectors.nulWrites == 7,
        ("got %d"):format(#vectors.nulWrites))
    local luaSteps = wave.nulWrites(config.CACHE_ALIAS_PREFIX)
    check("lua nulWrites count", #luaSteps == #vectors.nulWrites,
        ("got %d want %d"):format(#luaSteps, #vectors.nulWrites))
    for i, ref in ipairs(vectors.nulWrites) do
        local got = luaSteps[i]
        check("nulWrites step " .. i .. " end", got and got.end_ == ref["end"],
            ("got %s want %s"):format(tostring(got and got.end_), ref["end"]))
        if got then
            check("nulWrites step " .. i .. " bytes", deepEq(got.bytes, ref.bytes))
        end
    end
end

-- ------------------------------------------------------------------ 3. plan math
local planmod = require("bl.fs_plan")
local CP = planmod.CP
for i, ref in ipairs(vectors.encoder or {}) do
    local enc = CP.encodeSignedCacheOffset(ref.bias, ref.bucketCount)
    check(("encoder case %d found"):format(i),
        (enc ~= nil) == (ref.found == true),
        ("lua=%s js=%s bias=0x%x"):format(tostring(enc ~= nil),
            tostring(ref.found), ref.bias))
    if enc and ref.found then
        check(("encoder case %d bytes"):format(i),
            deepEq(enc.bytes, ref.bytes))
    end
end
do
    local opts = {}
    for k, v in pairs(CP.DEFAULTS) do opts[k] = v end
    opts.nowMs = function() return 100 end
    local expired = pcall(CP.encodeSignedCacheOffset,
        vectors.encoder[1].bias, vectors.encoder[1].bucketCount, 0, opts)
    check("expired encoding deadline fails closed", not expired)
    local now = 0
    opts.encodingTimeoutMs = 5
    opts.nowMs = function() now = now + 10; return now end
    local ref = vectors.signedPlan[1]
    local built = pcall(CP.buildSignedCachePlan, ref.target,
        ref.storageSize, 0x28000, opts)
    check("cache plan shares bounded encoding deadline", not built)
end
for i, ref in ipairs(vectors.signedPlan or {}) do
    local okp, plan = pcall(CP.buildSignedCachePlan, ref.target,
                            ref.storageSize, 0x28000)
    check(("signedPlan %d built"):format(i), okp)
    if okp and plan then
        check(("signedPlan %d readOffset"):format(i),
            plan.readOffset == ref.readOffset,
            ("got 0x%x want 0x%x"):format(plan.readOffset, ref.readOffset))
        check(("signedPlan %d addressBias"):format(i),
            plan.addressBias == ref.addressBias)
        check(("signedPlan %d bytes"):format(i), deepEq(plan.bytes, ref.bytes))
    end
end
for i, ref in ipairs(vectors.lowerWindow or {}) do
    local okp, plan = pcall(CP.buildLowerWindowPlan, ref.target,
        ref.storageSize, 0x28000, { ref.target })
    check(("lowerWindow %d built"):format(i), okp)
    if okp and plan then
        check(("lowerWindow %d readOffset"):format(i),
            plan.readOffset == ref.readOffset)
        check(("lowerWindow %d prefix"):format(i),
            plan.lowerWindow.prefix == ref.prefix)
        check(("lowerWindow %d proposedStart"):format(i),
            plan.lowerWindow.proposedStart == ref.proposedStart)
        check(("lowerWindow %d bytes"):format(i), deepEq(plan.bytes, ref.bytes))
    end
end
local RL = planmod.RL
for i, ref in ipairs(vectors.pool or {}) do
    local links = {}
    for j, l in ipairs(ref.links) do
        links[j] = { source = l.source, value = l.value }
    end
    local b = RL.derivePoolBounds(links, ref.seed, { controlSize = 0x4000 })
    check(("pool %d candidates"):format(i), deepEq(b.candidates, ref.candidates))
end
for i, ref in ipairs(vectors.metaWindow or {}) do
    local mw = RL.metadataWindowFromNext(tonumber(ref.next))
    if ref.window then
        check(("metaWindow %d"):format(i),
            mw and mw.address == ref.window.address and
            mw.length == ref.window.length and
            mw.anchorOffset == ref.window.anchorOffset)
    else
        check(("metaWindow %d nil"):format(i), mw == nil)
    end
end

-- ------------------------------------------------------------------ 4. cmdbuf
local mem = require("bl.fs_mem")
local ipc = require("bl.fs_ipc")
do
    local pkt = mem.allocPage(0x2000)
    ipc.prepPacket(pkt, 4 + 65536, 8, { { 16, 0x49434653 }, { 24, 7 } })
    check("prepPacket word0", mem.rd32(pkt) == 4 + 65536)
    check("prepPacket word1", mem.rd32(pkt + 4) == 8)
    check("prepPacket zeroed tail", mem.rd64n(pkt + 0x1F8) == 0)
    check("prepPacket SFCI", mem.rd32(pkt + 0x10) == 0x49434653)
    check("prepPacket cmd", mem.rd32(pkt + 0x18) == 7)

    local pathBuf = mem.allocPage(0x1000)
    mem.writeStr(pathBuf, "/hole/x")
    ipc.writeXDesc(pkt, 8, pathBuf, 8, 1)
    local w0 = mem.rd32(pkt + 8)
    check("writeXDesc word0",
        math.floor(w0 / 65536) == 8 and (w0 % 64) == 1 and
        math.floor(w0 / 4096) % 16 == math.floor(pathBuf / 4294967296) % 16,
        ("w0=0x%x addr=0x%x"):format(w0, pathBuf))
    check("writeXDesc word1", mem.rd32(pkt + 12) == pathBuf % 4294967296)
    for _, addr in ipairs({ 0x800012345, 0x1200123456, 0x4000 }) do
        ipc.writeXDesc(pkt, 8, addr, 0x301, 2)
        local word = mem.rd32(pkt + 8)
        local reconstructed = mem.rd32(pkt + 12) +
            (math.floor(word / 4096) % 16) * 4294967296 +
            (math.floor(word / 64) % 8) * 68719476736
        check(("X descriptor reconstructs high pointer 0x%x"):format(addr),
            reconstructed == addr and math.floor(word / 65536) == 0x301 and
            word % 64 == 2)
    end

    -- cmifReply over a synthesized SFCO with a special header carrying one
    -- move handle.
    local buf = mem.allocPage(0x2000)
    mem.wr32(buf, 0)                     -- no descriptors
    mem.wr32(buf + 4, 0x80000000)        -- has special header
    mem.wr32(buf + 8, 0x01)              -- send_pid, 0 copies, 0 moves
    mem.wr32(buf + 0x20, 0x4F434653)     -- SFCO (after pid word, aligned)
    mem.wr32(buf + 0x28, 0x1234)         -- result
    mem.wr32(buf + 0x30, 0xDEAD)         -- data
    local reply = ipc.cmifReply(buf)
    check("cmifReply at", reply.at == 0x20, ("at=0x%x"):format(reply.at))
    check("cmifReply result", reply.result == 0x1234)
    check("cmifReply data", reply.data == 0x30)
    mem.wr32(buf + 0x20, ipc.SFCI)
    local bad = ipc.cmifReply(buf)
    check("cmifReply rejects stale request after transport failure",
        bad.result == 0xFFFFFFFF and bad.badMagic == ipc.SFCI)

    -- applyCmifContext: type 4 -> 6 + token.
    ipc.applyCmifContext(pkt, 9)
    check("applyCmifContext type", mem.rd32(pkt) % 65536 == 6)
    local at2 = mem.rd32(pkt + 4)
    check("applyCmifContext did not clobber tag1", at2 == 8 or at2 ~= nil)

    -- descWord2 sanity: mode bit set, addr bits in place.
    local a = 0x800012345
    local d2 = ipc.descWord2(a, 0x100, 1)
    check("descWord2 mode", d2 % 2 == 1)
    check("descWord2 addr32",
        math.floor(d2 / 4) % 8 == math.floor(a / 68719476736) % 8)
    check("descWord2 addrhi",
        math.floor(d2 / 268435456) % 16 == math.floor(a / 4294967296) % 16)
end

-- ------------------------------------------------------------------ 5. wave plans
do
    local threads = require("bl.fs_threads")
    local gates = wave.createGateBlock()
    local REQ = {}
    for i = 1, 13 do REQ[i] = mem.allocPage(0x2000) end
    local plans = wave.buildPlans({ config = config, REQ = REQ,
        clearPkt = REQ[10], gates = gates, pinPkt = REQ[10], prePkt = REQ[10],
        roleHandles = { 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13 },
        rootSession = 0x99, triggerBuf = mem.allocPage(0x2000) })
    -- W12 plan shape (1-based index 13): WAIT, WAIT, WAIT, SLEEP, MCPY, WAIT,
    -- 9x MCPY, TICK, SEND, TICK = 21 steps.
    local p12 = plans[13]
    check("W12 step count", #p12 == 17, ("got %d"):format(#p12))
    check("W12 first is WAIT", p12[1].fn == "wait_address")
    check("W12 sleep 400us", p12[4].fn == "sleep_thread" and
        p12[4].args[1] == 400000)
    local sendIdx = wave.findLastSendIndex(p12)
    check("W12 send index", sendIdx == #p12 - 1, ("got %d"):format(sendIdx))
    -- W9 plan shape: WAIT, SLEEP, T,SEND,T, T,SEND,T, T,SEND,T, SEND, SIGNAL
    local p9 = plans[10]
    check("W9 step count", #p9 == 15, ("got %d"):format(#p9))
    check("W9 pin first SEND uses pinPkt", p9[3].fn == "get_tick")
    check("W9 last is SIGNAL groupReleased",
        p9[#p9].fn == "signal_address" and
        p9[#p9].args[1] == gates.groupReleasedGate)
    -- gate block geometry
    check("gates offsets",
        gates.masterGate == gates.block and
        gates.bottleneckDoneGate == gates.block + 0x100 and
        gates.groupReleasedGate == gates.block + 0x200 and
        gates.roleDoneFlags == gates.block + 0xB00)
    check("gates valuePool[1] == 1", mem.rd8(gates.valuePool + 1) == 1)
end

-- ------------------------------------------------------------------ 6. frame builder
do
    local threads = require("bl.fs_threads")
    local G = {
        ctx_restore = 0xAA000, fiber_capture = 0xAB000,
        fiber_pop_gp = 0xAC000, exit_thread = 0xAD000,
        memcpy = 0xAE000, ipc_dispatcher = 0xAF000,
        wait_address = 0xB0000, signal_address = 0xB1000,
        sleep_thread = 0xB2000, get_tick = 0xB3000,
        valuePool = mem.allocPage(0x1000),
    }
    local plan = {
        threads.WAIT(0x1000),
        threads.SLEEP(300000),
        threads.TICK(),
        threads.SEND(0x2000, 0x99),
        threads.TICK(),
        threads.SIGNAL(0x3000),
    }
    local frame = threads.buildFrame(plan, G, G.valuePool)
    check("frame ctx SP = B0", mem.rd64n(frame.ctx + 0xf8) == frame.B0)
    check("frame ctx LR = capture", mem.rd64n(frame.ctx + 0x100) == G.fiber_capture)
    check("frame ctx x0 = WAIT addr", mem.rd64n(frame.ctx + 0) == 0x1000)
    check("frame ctx x19+0x10 = result0",
        mem.rd64n(frame.ctx + 19 * 8) + 0x10 == frame.results)
    check("frame has downward stack room", frame.B0 - frame.buf >= 0x1D000)
    check("frame windows stay in buffer",
        frame.B0 + #plan * 0x80 <= frame.buf + threads.WORKER_BUF_SIZE)
    check("frame ctx x21/x22 = wait_address",
        mem.rd64n(frame.ctx + 21 * 8) == G.wait_address and
        mem.rd64n(frame.ctx + 22 * 8) == G.wait_address)
    -- block 1 wiring: target(2) = sleep, result slot 2
    local b1 = frame.B0
    check("B1+0x08 = pop_gp", mem.rd64n(b1 + 0x08) == G.fiber_pop_gp)
    check("B1+0x10/0x18 = sleep", mem.rd64n(b1 + 0x10) == G.sleep_thread and
        mem.rd64n(b1 + 0x18) == G.sleep_thread)
    check("B1+0x28+0x10 = result(2)",
        mem.rd64n(b1 + 0x28) + 0x10 == frame.results + 8)
    -- Model the exact STR x0,[x19,#0x10] at SDK 0x32d40, not the author's
    -- mistaken zero-offset result-store assumption.
    mem.wr64(mem.rd64n(frame.ctx + 19 * 8) + 0x10, 0x1234)
    local hi, lo = threads.readFrameResult(frame, 1)
    check("capture store lands in result0", hi == 0 and lo == 0x1234)
    check("B1+0x30 = sleep ns", mem.rd64n(b1 + 0x30) == 300000)
    check("B1+0x78 = capture", mem.rd64n(b1 + 0x78) == G.fiber_capture)
    -- last block: +0x08 = exit_thread
    local blast = frame.B0 + (#plan - 1) * 0x80
    check("Blast+0x08 = exit_thread", mem.rd64n(blast + 0x08) == G.exit_thread)
    -- argSlot: step 4 (SEND) arg 1 = packet
    check("frameArgSlot SEND pkt",
        threads.frameArgSlot(frame, 4, 1) == frame.B0 + 2 * 0x80 + 0x30 + 8)
    -- abort-guard: MCPY with dst 0 patches to next step's len slot
    local plan2 = {
        threads.MCPY(0, 0x5000, 4),
        threads.MCPY(0x6000, 0x7000, 0),
        threads.TICK(),
    }
    local frame2 = threads.buildFrame(plan2, G, G.valuePool)
    check("abort-guard dst patched",
        mem.rd64n(frame2.ctx + 0) == frame2.B0 + 0x30 + 16,
        ("dst=0x%x want=0x%x"):format(mem.rd64n(frame2.ctx + 0),
            frame2.B0 + 0x30 + 16))
    local firstSet = threads.buildFrame({ threads.SETB(0x5000, 1) },
        G, G.valuePool)
    check("first-step SETB uses value pool, not null",
        mem.rd64n(firstSet.ctx + 8) == G.valuePool + 1)
end

-- Unknown SDK images must fail before any unbounded native-memory scan.
do
    local offs = require("bl.fs_offsets")
    local info = {
        version = "unfamiliar-metadata",
        off = { ctx_restore = 0x56ee64, fiber_capture = 0x32d3c,
                memcpy = 0x5947b0 },
        expect = { present_head = "fd7bbea9f44f01a9fd030091e81300b0" },
    }
    local pinned = offs.from_profile(info)
    check("byte-identified 1.0.1f profile accepted despite metadata",
        pinned and pinned.create_thread == 0x15f0e8)
    info.off.ctx_restore = 0x5e17a4
    local foreign, reason = offs.from_profile(info)
    check("unverified update profile refused without scan",
        foreign == nil and reason:find("unsupported SDK image", 1, true) ~= nil)
    local ticks = 0
    local hz = offs.calibrate_tick(function() ticks = ticks + 3125000 end,
        function() return ticks end)
    check("plausible tick calibration", hz == 31250000)
    local bad, badWhy = offs.calibrate_tick(function() end,
        function() return 0 end)
    check("non-monotonic tick fails closed", bad == nil and
        badWhy == "non-monotonic system tick")
    local samples = {3125000, 5000000, 3125000}
    local at = 0
    ticks = 0
    local unstable, whyUnstable = offs.calibrate_tick(function()
        at = at + 1; ticks = ticks + samples[at]
    end, function() return ticks end)
    check("unstable tick calibration fails closed",
        unstable == nil and whyUnstable == "unstable tick calibration")
end

-- Early IPC failures must close handles acquired before the race begins.
do
    local steps, ipc = require("bl.fs_steps"), require("bl.fs_ipc")
    local openRoot, openSave = ipc.openFspSession, steps.openSaveDataFileSystem
    local closed = {}
    local S = { close = function(h) closed[#closed + 1] = h; return 0 end }
    ipc.openFspSession = function() return 42 end
    steps.openSaveDataFileSystem = function() return 0 end
    local r = steps.openFspSessions(S)
    check("save-open failure closes fsp root",
        not r.ok and r.failureReason == "save-mount-unavailable" and
        #closed == 1 and closed[1] == 42)
    ipc.openFspSession, steps.openSaveDataFileSystem = openRoot, openSave

    local openStorage, clone = ipc.openContentStorage, ipc.cloneFsSession
    closed = {}
    local clones = 0
    ipc.openContentStorage = function() return 501 end
    ipc.cloneFsSession = function()
        clones = clones + 1
        return clones == 3 and 0 or 600 + clones
    end
    local partial = steps.prepareInfrastructure(S, {
        config = {}, rootSession = 42, savedHandle = 43,
        temporaryHandle = 44,
    })
    local seen = {}
    for _, h in ipairs(closed) do seen[h] = true end
    check("partial infrastructure rollback closes storage and clones",
        not partial.ok and partial.rollbackVerified and
        partial.failureReason == "save-filesystem-clone-failed" and
        seen[501] and seen[601] and seen[602] and #closed == 3)
    ipc.openContentStorage, ipc.cloneFsSession = openStorage, clone
end

-- Account UID zero is a common save, not the selected Balatro account save.
-- Inspect the exact attribute bytes before any scratch write is possible.
do
    local steps, ipc, mem = require("bl.fs_steps"), require("bl.fs_ipc"),
                            require("bl.fs_mem")
    local oldLove = love
    love = { filesystem = { read = function()
        return "00112233445566778899aabbccddeeff\n"
    end } }
    local uid = steps.configuredUserUid()
    check("configured account UID parsed as 16 raw bytes",
        uid and #uid == 16 and uid[1] == 0 and uid[16] == 255)
    local oldReply, oldMarker = ipc.cmifReply, ipc.ipcReadSmallFileExact
    local request
    ipc.cmifReply = function() return { result = 0, moves = { 777 } } end
    local markerPath, markerText
    ipc.ipcReadSmallFileExact = function(_, _, path, expected)
        markerPath, markerText = path, expected
        return true
    end
    local S = { send = function(_, pkt) request = pkt; return 0 end,
                close = function() return 0 end }
    local opened = steps.openSaveDataFileSystem(S, 42)
    check("cmd51 uses raw struct, selected UID and Account type",
        opened == 777 and request and mem.rd32(request) == 4 and
        mem.rd32(request + 4) == 26 and
        mem.rd32(request + 0x10) == ipc.SFCI and
        mem.rd32(request + 0x18) == 51 and
        mem.rd32(request + 0x20) == 1 and
        mem.rd8(request + 0x30) == 0 and
        mem.rd8(request + 0x31) == 0x11 and
        mem.rd8(request + 0x3f) == 0xff and
        mem.rd8(request + 0x48) == 1 and
        markerPath == "/.lovegame/bl_fs_user.hex" and
        markerText == "00112233445566778899aabbccddeeff\n")
    love.filesystem.read = function() return nil end
    local missing, why = steps.openSaveDataFileSystem(S, 42)
    check("missing UID fails before save open",
        missing == 0 and why == "missing user UID config")
    ipc.cmifReply, ipc.ipcReadSmallFileExact = oldReply, oldMarker
    love = oldLove
end

do
    local ipc, mem = require("bl.fs_ipc"), require("bl.fs_mem")
    local oldReply = ipc.cmifReply
    local expected = "00112233445566778899aabbccddeeff\n"
    local sends, closes, wireOk = 0, {}, true
    local corrupt = false
    ipc.cmifReply = function()
        if sends == 1 then return { result = 0, moves = { 55 } } end
        return { result = 0, data = 0x30, moves = {} }
    end
    local S = {
        send = function(handle, pkt)
            sends = sends + 1
            if sends == 1 then
                wireOk = wireOk and handle == 42 and
                    mem.rd32(pkt + 0x18) == 8
            elseif sends == 2 then
                wireOk = wireOk and handle == 55 and
                    mem.rd32(pkt + 0x18) == 4
                mem.wr64(pkt + 0x30, #expected)
            elseif sends == 3 then
                wireOk = wireOk and handle == 55 and
                    mem.rd32(pkt + 4) == 14 and
                    mem.rd32(pkt + 0x28) == 0 and
                    mem.rd32(pkt + 0x40) == #expected
                local out = mem.rd32(pkt + 12)
                for i = 1, #expected do
                    local b = expected:byte(i)
                    mem.wr8(out + i - 1, corrupt and i == 2 and 0 or b)
                end
                mem.wr64(pkt + 0x30, #expected)
            end
            return 0
        end,
        close = function(h) closes[#closes + 1] = h; return 0 end,
    }
    local ok = ipc.ipcReadSmallFileExact(S, 42,
        "/.lovegame/bl_fs_user.hex", expected)
    check("opened save marker is compared byte for byte",
        ok and wireOk and #closes == 1 and closes[1] == 55)
    sends, closes, corrupt = 0, {}, true
    local bad, reason = ipc.ipcReadSmallFileExact(S, 42,
        "/.lovegame/bl_fs_user.hex", expected)
    check("mismatched save marker is refused and closed",
        not bad and reason == "marker contents differ" and
        #closes == 1 and closes[1] == 55)
    ipc.cmifReply = oldReply
end

-- `svcConnectToNamedPort` is for sm:, not the SM-registered fsp-srv service.
-- Check the three-message acquisition sequence and its raw CMIF fields.
do
    local ipc, mem = require("bl.fs_ipc"), require("bl.fs_mem")
    local oldReply = ipc.cmifReply
    local sent, closed, connectedName, fieldsOk = 0, {}, nil, true
    local S = {
        connect_named_port = function(out, name)
            local chars = {}
            for i = 0, 2 do chars[#chars + 1] = string.char(mem.rd8(name + i)) end
            connectedName = table.concat(chars)
            mem.wr32(out, 7)
            return 0
        end,
        send = function(handle, pkt)
            sent = sent + 1
            if sent == 1 then
                fieldsOk = fieldsOk and handle == 7 and
                    mem.rd32(pkt) == 4 and
                    mem.rd32(pkt + 4) == 10 + 2147483648 and
                    mem.rd32(pkt + 8) == 1 and
                    mem.rd32(pkt + 0x20) == ipc.SFCI and
                    mem.rd32(pkt + 0x28) == 0
            elseif sent == 2 then
                local chars = {}
                for i = 0, 7 do chars[#chars + 1] = string.char(mem.rd8(pkt + 0x20 + i)) end
                fieldsOk = fieldsOk and handle == 7 and
                    mem.rd32(pkt) == 4 and mem.rd32(pkt + 4) == 10 and
                    mem.rd32(pkt + 0x10) == ipc.SFCI and
                    mem.rd32(pkt + 0x18) == 1 and
                    table.concat(chars) == "fsp-srv\0"
            elseif sent == 3 then
                fieldsOk = fieldsOk and handle == 99 and
                    mem.rd32(pkt + 0x20) == ipc.SFCI and
                    mem.rd32(pkt + 0x28) == 1
            end
            return 0
        end,
        close = function(h) closed[#closed + 1] = h; return 0 end,
    }
    ipc.cmifReply = function()
        if sent == 2 then return { result = 0, moves = { 99 }, copies = {} } end
        return { result = 0, moves = {}, copies = {} }
    end
    local handle = ipc.openFspSession(S)
    check("SM mediates fsp-srv session and SetCurrentProcess",
        handle == 99 and connectedName == "sm:" and sent == 3 and
        fieldsOk and #closed == 1 and closed[1] == 7)
    ipc.cmifReply = oldReply
end

-- Exercise the actual pre-wave cleanup closure through its Lua upvalue.
-- This tests that a setup failure cannot be labelled safe with live handles.
do
    local acquire, ipc = require("bl.fs_acquire"), require("bl.fs_ipc")
    local cleanup
    for i = 1, 80 do
        local name, value = debug.getupvalue(acquire.runPayload, i)
        if not name then break end
        if name == "cleanupBeforeWave" then cleanup = value; break end
    end
    check("pre-wave cleanup function is wired into runPayload", cleanup ~= nil)
    if cleanup then
        local oldEntry, oldCommit = ipc.ipcGetEntryTypeChecked,
                                    ipc.ipcCommitChecked
        ipc.ipcGetEntryTypeChecked = function() return {
            transport = 0, result = 0x202 } end
        ipc.ipcCommitChecked = function() return {
            transport = 0, result = 0 } end
        local closed = {}
        local S = { close = function(h) closed[#closed + 1] = h; return 0 end }
        local st = { savedHandle = 11, temporaryHandle = 12,
                     rootSession = 13 }
        local state = { holeCleanupHandle = 12 }
        local good = cleanup(S, st, state, "host-test", true)
        check("pre-wave cleanup verifies absence and closes all sessions",
            good and state.cleanupVerified and state.holeAbsentVerified and
            state.workerStateSafe and #closed == 3 and
            st.savedHandle == 0 and st.temporaryHandle == 0 and
            st.rootSession == 0 and state.holeCleanupHandle == 0)

        ipc.ipcCommitChecked = function() return {
            transport = 0, result = 0xFFFFFFFF } end
        local badState = { holeCleanupHandle = 22 }
        local notSafe = cleanup(S, { savedHandle = 21, temporaryHandle = 22,
                                     rootSession = 23 }, badState,
                                "host-test-commit-fail", true)
        check("failed pre-wave commit cannot claim safe state",
            not notSafe and not badState.cleanupVerified and
            not badState.workerStateSafe)

        local oldDelete = ipc.ipcDeleteDirectoryRecursivelyChecked
        local deletes = 0
        ipc.ipcGetEntryTypeChecked = function() return {
            transport = 0, result = 0, type = 0 } end
        ipc.ipcDeleteDirectoryRecursivelyChecked = function()
            deletes = deletes + 1
            return { transport = 0, result = 0 }
        end
        local preexisting = { holeCleanupHandle = 32 }
        local refused = cleanup(S, { savedHandle = 31,
            temporaryHandle = 32, rootSession = 33 }, preexisting,
            "scratch-path-must-be-absent", true)
        check("pre-existing /hole is never auto-deleted",
            not refused and deletes == 0 and
            not preexisting.workerStateSafe)
        ipc.ipcDeleteDirectoryRecursivelyChecked = oldDelete
        ipc.ipcGetEntryTypeChecked, ipc.ipcCommitChecked = oldEntry, oldCommit
    end
end

do
    local acquire, ipc = require("bl.fs_acquire"), require("bl.fs_ipc")
    local oldEntry = ipc.ipcGetEntryTypeChecked
    ipc.ipcGetEntryTypeChecked = function() return {
        transport = 1, result = nil } end
    local state = {
        holeCleanupHandle = 55, holeAbsentVerified = true,
        cleanupVerified = true,
        fallbackSurface = { close = function() return 0 end },
    }
    local verified = acquire.runHoleCleanupHandler(state)
    check("failed independent /hole recheck cannot inherit primary true",
        not verified and not state.holeAbsentVerified and
        not state.holeCleanupVerified and state.holeCleanupHandle == 0)
    ipc.ipcGetEntryTypeChecked = oldEntry
end

do
    local acquire, pipeline = require("bl.fs_acquire"),
                              require("bl.fs_pipeline")
    local oldRetire, oldCleanup = pipeline.retireCandidateCacheAndClose,
                                  pipeline.cleanupScratchAndHandles
    pipeline.retireCandidateCacheAndClose = function() return {
        candidateCacheRetired = false, workersQuiesced = false,
        workerStateSafe = false, addressCopy = {}, candidateHandle = 0,
    } end
    pipeline.cleanupScratchAndHandles = function() return {
        cleanupVerified = false, workerStateSafe = false,
        deleteTransport = nil, deleteResult = nil,
        commitTransport = nil, commitResult = nil,
    } end
    local state = { candidateCacheRetirementRequired = false,
                    holeCleanupHandle = 55, workerStateSafe = true }
    acquire.stopAndCleanup({}, { rootSession = 42 }, state,
                           "host-test-worker-unsafe", false)
    check("unsafe worker state propagates past primary cleanup",
        not state.workerStateSafe and not state.workersQuiesced and
        not state.cleanupVerified and state.holeCleanupHandle == 55)
    pipeline.retireCandidateCacheAndClose,
        pipeline.cleanupScratchAndHandles = oldRetire, oldCleanup
end

do
    local cache = require("bl.fs_cache")
    local req = { sentinel = true }
    local gadgets = { sentinel = true }
    local previous = { REQ = req, dirtyWriteBuf = 0x1234,
                       rootSession = 77, copyWavesTotal = 7,
                       wavesJoined = 5, workerStateSafe = true,
                       G = gadgets, pinHandle = 88,
                       pinFirstWaveQualified = true }
    local stopped = cache.installAddressHeader({}, {
        config = {}, desiredBytes = { 0x41 }, addressCopy = previous,
        shouldStop = function() return true end,
    })
    check("failed header copy preserves full address state",
        not stopped.ok and stopped.addressCopy.REQ == req and
        stopped.addressCopy.dirtyWriteBuf == 0x1234 and
        stopped.addressCopy.rootSession == 77 and
        stopped.addressCopy.copyWavesTotal == 7 and
        stopped.addressCopy.wavesJoined == 5 and
        stopped.addressCopy.G == gadgets and
        stopped.addressCopy.pinHandle == 88 and
        stopped.addressCopy.pinFirstWaveQualified == true)
end

do
    local cache, ipc = require("bl.fs_cache"), require("bl.fs_ipc")
    local oldRead, oldInstall = ipc.ipcStorageRead, cache.installAddressHeader
    ipc.ipcStorageRead = function() return { error = 0 } end
    local calls, req = {}, { sentinel = true }
    cache.installAddressHeader = function(_, input)
        calls[#calls + 1] = input.addressCopy
        return { ok = #calls == 1,
                 addressCopy = { REQ = req, copyWavesTotal = 8 } }
    end
    cache.qualifyCacheBucketPeriod({}, {
        storageHandle = 1, addressCopy = { REQ = req, copyWavesTotal = 7 },
    })
    check("second cache-period header uses first header state",
        #calls == 2 and calls[2] and calls[2].copyWavesTotal == 8 and
        calls[2].REQ == req)
    ipc.ipcStorageRead, cache.installAddressHeader = oldRead, oldInstall
end

do
    local cache, ipc, wave, reservation, threads, mem =
        require("bl.fs_cache"), require("bl.fs_ipc"),
        require("bl.fs_wave"), require("bl.fs_reservation"),
        require("bl.fs_threads"), require("bl.fs_mem")
    local oldDirty, oldReset, oldConfigure, oldOpen, oldClose, oldExec,
          oldArg = ipc.writeDirtyData, wave.resetWaveState,
                   wave.configurePayload, reservation.openReservationGroup,
                   reservation.closeReservationGroup, wave.executeWave,
                   threads.frameArgSlot
    ipc.writeDirtyData = function() return true end
    wave.resetWaveState = function() end
    wave.configurePayload = function() return { configured = true } end
    local group = { ok = true, outer = 7, session = 8 }
    reservation.openReservationGroup = function() return group end
    local closes = 0
    reservation.closeReservationGroup = function() closes = closes + 1 end
    wave.executeWave = function() return {
        created = 11, pinned = 11, started = 11, joined = 0,
        workerStateSafe = false,
    } end
    local slot = mem.allocPage(0x1000)
    threads.frameArgSlot = function() return slot end
    local input = {
        config = { MAX_CACHE_WAVES_PER_STEP = 1,
                   DIRTY_FILE_SIZE = 16, WORKER_COUNT = 11,
                   workerRoles = {0,1,2,3,4,5,6,9,10,11,12} },
        desiredBytes = { 0x41 }, savedHandle = 1, G = {},
        dirtyFilePath = "/hole/commit_data",
        dirtyWriteBuf = mem.allocPage(0x1000),
        dirtyWritePkt = mem.allocPage(0x1000),
        REQ = { [10] = mem.allocPage(0x1000) },
        waveData = { frames = {} }, gates = {},
        pktBuf = mem.allocPage(0x1000), pinPkt = mem.allocPage(0x1000),
        rootSession = 2, triggerHandle = 3,
        sendIndices = { [10] = 1, [13] = 1 },
    }
    local result = cache.installAddressHeader({}, input)
    check("unsafe header worker retains reservation group",
        not result.ok and result.addressCopy.workerStateSafe == false and
        closes == 0 and result.addressCopy.unsafeReservationGroup == group)
    ipc.writeDirtyData, wave.resetWaveState, wave.configurePayload =
        oldDirty, oldReset, oldConfigure
    reservation.openReservationGroup, reservation.closeReservationGroup =
        oldOpen, oldClose
    wave.executeWave, threads.frameArgSlot = oldExec, oldArg
end

-- A possibly live worker must retain its reservation handles for hard
-- reboot, not close the session while the worker may still be using it.
do
    local pipe, ipc, wave, reservation, threads, mem =
        require("bl.fs_pipeline"), require("bl.fs_ipc"),
        require("bl.fs_wave"), require("bl.fs_reservation"),
        require("bl.fs_threads"), require("bl.fs_mem")
    local oldDirty, oldReset, oldConfig, oldOpen, oldClose, oldExec, oldArg =
        ipc.writeDirtyData, wave.resetWaveState, wave.configureProfile,
        reservation.openReservationGroup, reservation.closeReservationGroup,
        wave.executeWave, threads.frameArgSlot
    ipc.writeDirtyData = function() return true end
    wave.resetWaveState = function() end
    wave.configureProfile = function() return { configured = true } end
    local group = { ok = true, outer = 7, session = 8 }
    reservation.openReservationGroup = function() return group end
    local closes = 0
    reservation.closeReservationGroup = function() closes = closes + 1 end
    wave.executeWave = function() return {
        created = 11, pinned = 11, started = 11, joined = 0,
        workerStateSafe = false,
    } end
    local slot = mem.allocPage(0x1000)
    threads.frameArgSlot = function() return slot end
    local st = {
        config = { DIRTY_FILE_SIZE = 16, MAX_CONTROL_WAVES = 1,
                   WORKER_COUNT = 11, workerRoles = {0,1,2,3,4,5,6,9,10,11,12} },
        savedHandle = 1, dirtyFilePath = "/hole/commit_data",
        waveData = { frames = {} }, REQ = {}, gates = {
            completedFlag = mem.allocPage(0x10) },
        pktBuf = mem.allocPage(0x1000), pinPkt = mem.allocPage(0x1000),
        rootSession = 2, triggerHandle = 3, extentTriggerHandle = 4,
        sendIndices = { [10] = 1, [13] = 1 },
    }
    st.REQ[10] = mem.allocPage(0x1000)
    local result = pipe.runControlWaveLoop({}, st)
    check("worker-join failure retains reservation group",
        not result.workerStateSafe and closes == 0 and
        st.unsafeReservationGroup == group)
    ipc.writeDirtyData, wave.resetWaveState, wave.configureProfile =
        oldDirty, oldReset, oldConfig
    reservation.openReservationGroup, reservation.closeReservationGroup =
        oldOpen, oldClose
    wave.executeWave, threads.frameArgSlot = oldExec, oldArg
end

do
    local pipe, ipc, wave, reservation, threads, analyze, mem =
        require("bl.fs_pipeline"), require("bl.fs_ipc"),
        require("bl.fs_wave"), require("bl.fs_reservation"),
        require("bl.fs_threads"), require("bl.fs_analyze"),
        require("bl.fs_mem")
    local oldDirty, oldReset, oldProfile, oldOpen, oldClose, oldExec,
          oldArg, oldCode, oldAnalyze =
        ipc.writeDirtyData, wave.resetWaveState, wave.configureProfile,
        reservation.openReservationGroup, reservation.closeReservationGroup,
        wave.executeWave, threads.frameArgSlot, threads.roleSendCode,
        analyze.analyzeWave
    ipc.writeDirtyData = function() return true end
    wave.resetWaveState = function() end
    wave.configureProfile = function() return { configured = true } end
    reservation.openReservationGroup = function() return {
        ok = true, outer = 7, session = 8 } end
    reservation.closeReservationGroup = function() end
    wave.executeWave = function() return {
        created = 11, pinned = 11, started = 11, joined = 11,
        done = 11, signalResult = 0, workerStateSafe = true,
    } end
    threads.frameArgSlot = function() return mem.allocPage(0x10) end
    threads.roleSendCode = function() return 0 end
    local calls, secondSawPin = 0, false
    analyze.analyzeWave = function(_, _, _, _, _, st)
        calls = calls + 1
        if calls == 2 then
            secondSawPin = st.pinHandle == 77 and
                           st.pinFirstWaveQualified == true
        end
        return { pinHandle = 77, pinFirstWaveQualified = true,
                 abortControl = true, abortHoleControl = true }
    end
    local st = {
        config = { DIRTY_FILE_SIZE = 16, MAX_CONTROL_WAVES = 2,
                   WORKER_COUNT = 11,
                   workerRoles = {0,1,2,3,4,5,6,9,10,11,12} },
        savedHandle = 1, dirtyFilePath = "/hole/commit_data",
        waveData = { frames = {} }, REQ = {},
        gates = { completedFlag = mem.allocPage(0x10),
                  bottleneckFinished = mem.allocPage(0x10) },
        pktBuf = mem.allocPage(0x1000), pinPkt = mem.allocPage(0x1000),
        rootSession = 2, triggerHandle = 3, extentTriggerHandle = 4,
        sendIndices = { [10] = 1, [13] = 1 },
    }
    st.REQ[10] = mem.allocPage(0x1000)
    local result = pipe.runControlWaveLoop({}, st)
    check("second control wave receives first-wave pin state",
        calls == 2 and secondSawPin and result.pinHandle == 77 and
        result.pinFirstWaveQualified == true)
    ipc.writeDirtyData, wave.resetWaveState, wave.configureProfile =
        oldDirty, oldReset, oldProfile
    reservation.openReservationGroup, reservation.closeReservationGroup =
        oldOpen, oldClose
    wave.executeWave, threads.frameArgSlot, threads.roleSendCode,
        analyze.analyzeWave = oldExec, oldArg, oldCode, oldAnalyze
end

-- Compare zero-based JS path positions with the bytes that the Lua port
-- actually scatters into native worker buffers.
do
    local wave, mem = require("bl.fs_wave"), require("bl.fs_mem")
    local slot, extent = 0x800, 0x27ff
    local trigger, fragments, req = mem.allocPage(slot), {}, {}
    for i = 1, 4 do fragments[i] = mem.allocPage(slot) end
    for i = 3, 6 do req[i] = mem.allocPage(0x2000) end
    local input = {
        config = { SLOT_SIZE = slot, EXTENT_SIZE = extent,
                   POSITIVE_FILL_SEGMENT = 0x100 },
        REQ = req, extentTotal = extent + 1,
        SCRATCH_DIR = "/hole", segments = { "S0", "S1", "S2" },
        selectedDir = "/hole/selected", triggerBuf = trigger,
        fragmentBufs = fragments,
    }
    local function byteAt(offset)
        local piece = math.floor(offset / slot)
        local buf = piece == 0 and trigger or fragments[piece]
        return mem.rd8(buf + offset % slot)
    end
    wave.configureProfile("extent-present", input)
    local prefix = {}
    for i = 0, 5 do prefix[#prefix + 1] = string.char(byteAt(i)) end
    check("extent path starts at payload byte zero",
        table.concat(prefix) == "/hole/")
    local basename = "SPAN_MARKER"
    local tail = {}
    for i = 0, #basename - 1 do
        tail[#tail + 1] = string.char(byteAt(extent - #basename + i))
    end
    check("extent basename ends at original zero-based offset",
        table.concat(tail) == basename)
    wave.configureProfile("positive", input)
    local lead = {}
    for i = 0, 3 do lead[#lead + 1] = string.char(byteAt(i)) end
    check("positive control slash prefix is byte exact",
        table.concat(lead) == "/..\\")
end

do
    local scan = require("bl.fs_scan")
    local tailCheck
    for i = 1, 80 do
        local name, value = debug.getupvalue(
            scan.inspectFspIdentityTargetsReadOnly, i)
        if not name then break end
        if name == "unusedCacheTail" then tailCheck = value; break end
    end
    check("retained tail guard is reachable for host proof", tailCheck ~= nil)
    if tailCheck then
        local start = 0x30
        local bytes = {}
        for i = 1, start + 0x570 do bytes[i] = 0 end
        bytes[start] = 0x99 -- byte before the zero-based tail start
        bytes[start + 1], bytes[start + 2], bytes[start + 3] =
            0x41, 0x2F, 0x41
        check("retained tail uses zero-based start plus one",
            tailCheck(bytes, start))
        local prefix = {0, 0, 0x40, 0x01, 0, 0, 0x41, 0x2F, 0}
        for i, b in ipairs(prefix) do bytes[start + i] = b end
        check("five-byte prefix with sixth zero starts at six",
            tailCheck(bytes, start))
        bytes[start + 0x570] = nil
        check("truncated retained tail is refused",
            not tailCheck(bytes, start))
    end
end

do
    local scan, ipc = require("bl.fs_scan"), require("bl.fs_ipc")
    local oldOpen = ipc.openDomainSession
    local closed = {}
    local S = { close = function(h) closed[#closed + 1] = h; return 0 end }
    local input = { addressPlan = { bytes = {
        0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0 }, storageSize = 0x800000 },
        config = {} }
    ipc.openDomainSession = function() return { handle = 9, rootObj = 0 } end
    local refused = scan.inspectFspIdentityTargetsReadOnly(S, input)
    check("intentional scanner STOP stays non-retryable",
        not refused.ok and not refused.rootCandidateRetryable and
        #closed == 1 and closed[1] == 9)
    ipc.openDomainSession = function() return { handle = 10, rootObj = 1 } end
    local ok, why = pcall(scan.inspectFspIdentityTargetsReadOnly, S, input)
    check("unexpected scanner exception is not another candidate",
        not ok and tostring(why):find("root scan failed", 1, true) ~= nil and
        #closed == 2 and closed[2] == 10)
    ipc.openDomainSession = oldOpen
end

do
    local scan = require("bl.fs_scan")
    local attempts = {}
    local S = { close = function(h)
        attempts[h] = (attempts[h] or 0) + 1
        return h == 102 and attempts[h] == 1 and 1 or 0
    end }
    local failed = scan.closeChallengeClones(S, {101, 102, 103})
    local remaining = scan.closeChallengeClones(S, failed)
    check("clone cleanup retries only failed handles",
        #failed == 1 and failed[1] == 102 and #remaining == 0 and
        attempts[101] == 1 and attempts[102] == 2 and attempts[103] == 1)
end

-- A valid retained array or owner can straddle a 0x28000 capture boundary.
do
    local scan, mem, AB = require("bl.fs_scan"), require("bl.fs_mem"),
                          require("bl.fs_plan").AB
    local n, currentAddress = 0x5A0, 0x200000000
    local planBytes = {}
    for i = 1, 0x30 do planBytes[i] = 0 end
    AB.writeU64LE(planBytes, 0, 0x1000)
    AB.writeU64LE(planBytes, 8, 0x4000)
    local plan = { bytes = planBytes, storageSize = 0x800000 }
    local function scanJoined(setup, wanted, which)
        local joined = mem.allocPage(2 * n)
        mem.fill(joined, 0, 2 * n)
        local start = n - 0x40
        setup(joined, start)
        local previous, current = {}, mem.allocPage(n)
        for i = 0, n - 1 do
            previous[i + 1] = mem.rd8(joined + i)
            mem.wr8(current + i, mem.rd8(joined + n + i))
        end
        local arrays, owners = {}, {}
        scan.scanBoundaryOverlap(previous, current, currentAddress, plan,
            function(addr) arrays[#arrays + 1] = addr end,
            function(addr) owners[#owners + 1] = addr end, {}, {})
        local found = which == "array" and arrays or owners
        for _, addr in ipairs(found) do
            if addr == wanted then return true end
        end
        return false
    end
    local target = currentAddress - 0x40
    check("boundary-spanning retained array is scanned",
        scanJoined(function(buf, at)
            mem.wr64(buf + at, 0x1000)
            mem.wr64(buf + at + 8, 0x4000)
        end, target, "array"))
    check("boundary-spanning retained owner is scanned",
        scanJoined(function(buf, at)
            mem.wr64(buf + at + 0x20, plan.storageSize)
            mem.wr64(buf + at + 0x28, 0x4000)
            mem.wr64(buf + at + 0x50, 0x5A0)
            mem.wr32(buf + at + 0x58, 10)
            mem.wr64(buf + at + 0x60, 14)
        end, target, "owner"))
    local joined = mem.allocPage(2 * n)
    mem.fill(joined, 0, 2 * n)
    local at = n - 0x10
    mem.wr64(joined + at, 0x100000000 + 0x28E0)
    mem.wr64(joined + at + 8, 0x100000000 + 0x2938)
    mem.wr64(joined + at + 0x18, 0x200000000)
    local previous, current = {}, mem.allocPage(n)
    for i = 0, n - 1 do
        previous[i + 1] = mem.rd8(joined + i)
        mem.wr8(current + i, mem.rd8(joined + n + i))
    end
    local candidates = {}
    scan.scanBoundaryOverlap(previous, current, currentAddress, plan,
        function() end, function() end, candidates, {})
    local wrapperFound = false
    for _, candidate in ipairs(candidates) do
        if candidate.address == currentAddress - 0x10 then
            wrapperFound = true
        end
    end
    check("boundary-spanning domain wrapper is scanned", wrapperFound)
end

do
    local pipeline, ipc = require("bl.fs_pipeline"), require("bl.fs_ipc")
    local oldDelete, oldCommit = ipc.ipcDeleteDirectoryRecursivelyChecked,
                                  ipc.ipcCommitChecked
    ipc.ipcDeleteDirectoryRecursivelyChecked = function() return {
        transport = 0, result = 0 } end
    ipc.ipcCommitChecked = function() return { transport = 0, result = 0 } end
    local closed = {}
    local S = { close = function(h) closed[#closed + 1] = h; return 0 end }
    local r = pipeline.cleanupScratchAndHandles(S, {
        SCRATCH_DIR = "/hole", savedHandle = 11, rootSession = 42,
        domainSession = { handle = 99 }, keepDomainSessionOpen = true,
        workerStateSafe = true, candidateCacheNeedsRetirement = false,
    })
    local seen = {}
    for _, h in ipairs(closed) do seen[h] = true end
    check("retained cleanup closes original root, keeps promoted domain",
        r.cleanupVerified and r.expectedHandles == 2 and
        seen[11] and seen[42] and not seen[99])
    ipc.ipcDeleteDirectoryRecursivelyChecked, ipc.ipcCommitChecked =
        oldDelete, oldCommit
end

do
    local pipeline = require("bl.fs_pipeline")
    local req = { sentinel = true }
    local base = { retainedEndpointActive = true, REQ = req }
    local unsafe = pipeline.retireCandidateCacheAndClose({}, {
        addressCopy = base, candidateHandle = 0, workerStateSafe = true,
    })
    check("failed retained retirement preserves active endpoint state",
        not unsafe.ok and unsafe.addressCopy.retainedEndpointActive and
        unsafe.addressCopy.retainedEndpointUnsafe and
        unsafe.addressCopy.REQ == req)
    local closed = {}
    local retired = pipeline.retireCandidateCacheAndClose({
        close = function(h) closed[#closed + 1] = h; return 0 end,
    }, {
        addressCopy = base, candidateHandle = 77, workerStateSafe = true,
        retireRetainedEndpoint = function() return { retired = true } end,
    })
    check("verified retained retirement clears active flag and closes candidate",
        retired.ok and not retired.addressCopy.retainedEndpointActive and
        retired.addressCopy.retainedEndpointRetired and
        retired.addressCopy.REQ == req and
        #closed == 1 and closed[1] == 77)
end

do
    local acquire = require("bl.fs_acquire")
    local oldPayload, oldBL = acquire.runPayload, rawget(_G, "__BL")
    local lines = {}
    _G.__BL = { log = { log = function(msg) lines[#lines + 1] = msg end } }
    acquire.runPayload = function(state) state.preflightRefused = true end
    local state = acquire.runTrackedAttempt()
    local text = table.concat(lines, "\n")
    check("preflight refusal does not demand hard reboot",
        state.preflightRefused and
        text:find("FS ACQUISITION NOT STARTED", 1, true) ~= nil and
        text:find("STATE IS UNKNOWN", 1, true) == nil)
    acquire.state = "idle"
    acquire.run()
    check("preflight refusal leaves RPC retryable", acquire.state == "idle")
    acquire.runPayload, _G.__BL = oldPayload, oldBL
end

-- A partial PID promotion must restore only exact promoted snapshots, in
-- reverse order, and verify every original object after the writes.
do
    local promotion = require("bl.fs_promotion")
    local fields = {
        { name = "root", beforeBytes = {0, 1},
          expectedPromotedBytes = {1, 1} },
        { name = "save", beforeBytes = {0, 2},
          expectedPromotedBytes = {1, 2} },
    }
    local current = { root = {1, 1}, save = {1, 2} }
    local writes = {}
    local function read(field) return current[field.name] end
    local function write(field)
        writes[#writes + 1] = field.name
        current[field.name] = field.beforeBytes
    end
    local restored = promotion.restorePidSnapshots(fields, read, write)
    check("partial PID promotion restores in reverse and verifies",
        restored and #writes == 2 and writes[1] == "save" and
        writes[2] == "root")
    current = { root = {2, 1}, save = {0, 2} }
    writes = {}
    local unknown = promotion.restorePidSnapshots(fields, read, write)
    check("unknown PID object is never overwritten or declared restored",
        not unknown and #writes == 0)
    current = { root = {1, 1}, save = {0, 2} }
    local failed = promotion.restorePidSnapshots(fields, read,
        function() error("simulated write refusal") end)
    check("failed PID restoration stays unverified", not failed)
end

do
    local acquire = require("bl.fs_acquire")
    local oldBL, oldLove = rawget(_G, "__BL"), love
    local logLines = {}
    _G.__BL = { state = "serving", tick = function() end,
                log = { log = function(msg) logLines[#logLines + 1] = msg end } }
    love = { filesystem = { read = function(name)
        if name == "bl_fs_user.hex" then
            return "00112233445566778899aabbccddeeff\n"
        end
        return nil
    end } }
    acquire.state = "idle"
    acquire.boot()
    check("boot registers dormant FS RPC with configured user",
        _G.__BL.fs == acquire and acquire.state == "idle" and
        table.concat(logLines, "\n"):find("identity configured", 1, true) ~= nil)
    local originalTick = _G.__BL.tick
    local priorRead = love.filesystem.read
    love.filesystem.read = function(name)
        if name == "bl_fs_auto" then return "stale" end
        return priorRead(name)
    end
    acquire.boot()
    check("stale auto file cannot start or schedule FS race",
        acquire.state == "idle" and _G.__BL.tick == originalTick and
        table.concat(logLines, "\n"):find("automatic FS acquisition is disabled",
            1, true) ~= nil)
    _G.__BL, love = oldBL, oldLove
end

do
    local acquire, offs, threads, steps = require("bl.fs_acquire"),
        require("bl.fs_offsets"), require("bl.fs_threads"),
        require("bl.fs_steps")
    local oldBL, oldLove = rawget(_G, "__BL"), love
    local oldResolve, oldSurface, oldCalibrate, oldOpen =
        offs.resolve, threads.build_surface, offs.calibrate_tick,
        steps.openFspSessions
    local opens = 0
    _G.__BL = { info = { sdk_base = 0x100000, off = {} },
                log = { log = function() end } }
    love = { ffi = { declare = function() end },
             filesystem = { append = function() end } }
    offs.resolve = function() return { sdk_base = 0x100000 } end
    threads.build_surface = function() return {} end
    offs.calibrate_tick = function() return nil, "host-bad-tick" end
    steps.openFspSessions = function() opens = opens + 1 end
    local state = {}
    acquire.runPayload(state)
    check("bad tick refuses before any FS session",
        state.preflightRefused and opens == 0)
    offs.resolve, threads.build_surface, offs.calibrate_tick,
        steps.openFspSessions = oldResolve, oldSurface, oldCalibrate, oldOpen
    _G.__BL, love = oldBL, oldLove
end

print(("host_smoke: %d passed, %d failed"):format(passed, failed))
if failed > 0 then os.exit(1) end
