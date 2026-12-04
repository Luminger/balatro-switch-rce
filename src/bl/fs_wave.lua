-- fs_wave.lua — the wave engine.
-- Port of CivSwitchFS src/core/helpers/wave.mjs (buildPlans, configureProfile,
-- configurePayload, nulWrites, analyzeWave, queryCanaryHealth) and
-- src/core/wave/orchestration.js (createGateBlock, buildWaveFrames,
-- resetWaveState, executeWave, collectSpans, qualifyOverlap, findLastSendIndex).
-- Behavior parity over elegance; every gate keeps its CivSwitch name.
local mem = require("bl.fs_mem")
local ipc = require("bl.fs_ipc")
local threads = require("bl.fs_threads")

local M = { tickHz = 31250000 }

function M.ticksToUs(ticks)
    return ticks / M.tickHz * 1e6
end

-- ── Gate block (orchestration.js:32-50) ────────────────────────────────────

function M.createGateBlock()
    local block = mem.allocPage(0x10000)
    mem.fill(block, 0, 0x10000)
    -- value pool for SETB: 256 bytes at +0xC00 (block is zeroed; SETB(1)
    -- needs [pool+1] == 1 etc.).
    local pool = block + 0xC00
    for v = 0, 255 do mem.wr8(pool + v, v) end
    return {
        block = block,
        masterGate         = block,
        bottleneckDoneGate = block + 0x100,
        groupReleasedGate  = block + 0x200,
        guardLaunchedGate  = block + 0x300,
        bottleneckFinished = block + 0x400,
        completedFlag      = block + 0x500,
        earlyHole          = block + 0x600,
        sampledCompleted   = block + 0x700,
        sampledEarlyHole   = block + 0x800,
        zeroByte           = block + 0x900,
        spacingDecision    = block + 0xA00,
        roleDoneFlags      = block + 0xB00,
        valuePool          = pool,
    }
end

-- ── Wave planning (wave.mjs:41-138) ────────────────────────────────────────

function M.buildPlans(input)
    local config, REQ = input.config, input.REQ
    local clearPkt, gates, pinPkt, prePkt = input.clearPkt, input.gates,
                                             input.pinPkt, input.prePkt
    local roleHandles, triggerBuf = input.roleHandles, input.triggerBuf
    local plans = {}

    local active = {}
    for _, r in ipairs(config.workerRoles) do active[r + 1] = true end

    for i = 0, 12 do
        if not active[i + 1] then
            plans[i + 1] = { threads.SLEEP(0) }
        else
            local steps = { threads.WAIT(gates.masterGate) }

            if i < 10 then
                steps[#steps + 1] = threads.SLEEP(config.roleDelays[i + 1])
            end
            if i >= 10 and i < 12 then
                steps[#steps + 1] = threads.WAIT(gates.groupReleasedGate)
                steps[#steps + 1] = threads.SLEEP(config.guardDelays[i - 9])
            end
            if i == 12 then
                steps[#steps + 1] = threads.WAIT(gates.groupReleasedGate)
                steps[#steps + 1] = threads.WAIT(gates.guardLaunchedGate)
                steps[#steps + 1] = threads.SLEEP(400000)
                steps[#steps + 1] = threads.MCPY(gates.spacingDecision,
                                                 gates.bottleneckFinished, 4)
                steps[#steps + 1] = threads.WAIT(gates.bottleneckDoneGate)
                steps[#steps + 1] = threads.MCPY(gates.sampledCompleted,
                                                 gates.completedFlag, 4)
                steps[#steps + 1] = threads.MCPY(gates.sampledEarlyHole,
                                                 gates.earlyHole, 4)
                steps[#steps + 1] = threads.MCPY(0, gates.sampledCompleted, 4)
                steps[#steps + 1] = threads.MCPY(triggerBuf, gates.zeroByte, 0)
                steps[#steps + 1] = threads.MCPY(0, gates.sampledEarlyHole, 4)
                steps[#steps + 1] = threads.MCPY(triggerBuf, gates.zeroByte, 0)
                steps[#steps + 1] = threads.MCPY(0, gates.spacingDecision, 4)
                steps[#steps + 1] = threads.MCPY(triggerBuf, gates.zeroByte, 0)
            end
            if i == 9 then
                steps[#steps + 1] = threads.TICK()
                steps[#steps + 1] = threads.SEND(pinPkt, input.rootSession)
                steps[#steps + 1] = threads.TICK()
                steps[#steps + 1] = threads.TICK()
                steps[#steps + 1] = threads.SEND(clearPkt, input.rootSession)
                steps[#steps + 1] = threads.TICK()
                steps[#steps + 1] = threads.TICK()
                steps[#steps + 1] = threads.SEND(prePkt, input.rootSession)
                steps[#steps + 1] = threads.TICK()
            end
            if i == 11 then
                steps[#steps + 1] = threads.MCPY(gates.earlyHole,
                                                 gates.bottleneckFinished, 4)
                steps[#steps + 1] = threads.SIGNAL(gates.guardLaunchedGate)
            end

            steps[#steps + 1] = threads.TICK()
            steps[#steps + 1] = threads.SEND(REQ[i + 1], roleHandles[i + 1])
            steps[#steps + 1] = threads.TICK()

            if i == 1 then
                steps[#steps + 1] = threads.SETB(gates.bottleneckFinished, 1)
                steps[#steps + 1] = threads.SIGNAL(gates.bottleneckDoneGate)
            end
            if i == 9 then
                steps[#steps + 1] = threads.SIGNAL(gates.groupReleasedGate)
            end
            if i == 0 or (i >= 2 and i <= 8) or i == 10 or i == 11 then
                steps[#steps + 1] = threads.SETB(gates.completedFlag, 1)
                steps[#steps + 1] = threads.SETB(gates.roleDoneFlags + i, 1)
            end
            plans[i + 1] = steps
        end
    end
    return plans
end

-- ── Trigger payload configuration (wave.mjs:140-219) ───────────────────────

local function writeIntoPayload(payload, text, offset)
    -- offset is a JS-style zero-based byte offset; Lua arrays are 1-based.
    for i = 1, #text do payload[offset + i] = string.byte(text, i) end
end

local function scatterPayload(payload, config, REQ, fragmentBufs, triggerBuf)
    local pieces = {}
    local at = 0
    while at < #payload do
        local fin = math.min(at + config.SLOT_SIZE, #payload)
        local piece = {}
        for i = at + 1, fin do piece[#piece + 1] = payload[i] end
        pieces[#pieces + 1] = piece
        at = fin
    end
    for i = 1, #pieces[1] do
        mem.wr8(triggerBuf + i - 1, pieces[1][i])
    end
    for p = 2, #pieces do
        for k = 1, #pieces[p] do
            mem.wr8(fragmentBufs[p - 1] + k - 1, pieces[p][k])
        end
        ipc.writeXDesc(REQ[p + 1], 8, fragmentBufs[p - 1], #pieces[p])
    end
end

function M.configureProfile(profile, input)
    local config, REQ = input.config, input.REQ
    local extentTotal = input.extentTotal
    local payload = {}
    local positive = profile == "positive"
    for i = 1, extentTotal do payload[i] = positive and 0x42 or 0x2F end
    payload[extentTotal] = 0

    if positive then
        local fs = config.POSITIVE_FILL_SEGMENT
        while fs < 0x2340 do
            payload[fs + 1] = 0x2F
            fs = fs + config.POSITIVE_FILL_SEGMENT + 1
        end
        writeIntoPayload(payload, input.selectedDir, 0x2340)
        for i = 0x2340 + #input.selectedDir + 1, config.EXTENT_SIZE do
            payload[i] = 0x2F
        end
        writeIntoPayload(payload, "/..\\", 0)
    elseif profile == "extent-absent" or profile == "extent-present" then
        writeIntoPayload(payload, input.SCRATCH_DIR .. "/", 0)
        for i = 1, #input.segments do
            writeIntoPayload(payload, "/" .. input.segments[i] .. "/",
                             i * config.SLOT_SIZE)
        end
        local basename = (profile == "extent-absent") and "SPAN_ABSENT"
                         or "SPAN_MARKER"
        writeIntoPayload(payload, basename, config.EXTENT_SIZE - #basename)
    else
        writeIntoPayload(payload, "/../", 0)
    end

    scatterPayload(payload, config, REQ, input.fragmentBufs, input.triggerBuf)
    return { configured = true }
end

function M.configurePayload(tailBytes, input)
    local config, REQ = input.config, input.REQ
    local payloadLen = config.MARKER_OFFSET + #tailBytes + 1
    local payload = {}
    for i = 1, payloadLen do payload[i] = 0x42 end
    payload[1], payload[2], payload[3], payload[4] = 0x2F, 0x2E, 0x2E, 0x5C
    for i = 1, #tailBytes do
        payload[config.MARKER_OFFSET + i] = tailBytes[i]
    end
    payload[payloadLen] = 0
    scatterPayload(payload, config, REQ, input.fragmentBufs, input.triggerBuf)
    return { configured = true }
end

-- nulWrites (wave.mjs:375-390). end_ values are BYTE COUNTS, matching the
-- JS 0-based exclusive ends exactly (verified against gen_reference.cjs).
function M.nulWrites(desired)
    local last = 0  -- 1-based index of the last nonzero byte
    for i = #desired, 1, -1 do
        if desired[i] ~= 0 then last = i break end
    end
    if last >= #desired then error("nulWrites: needs trailing zero") end
    local ends = { last }               -- count through the last nonzero
    for li = last, 1, -1 do             -- zeros at JS index li-1 -> count li-1
        if desired[li] == 0 then ends[#ends + 1] = li - 1 end
    end
    local steps = {}
    for _, e in ipairs(ends) do
        local bytes = {}
        for i = 1, e do bytes[i] = desired[i] ~= 0 and desired[i] or 0x42 end
        steps[#steps + 1] = { end_ = e, bytes = bytes }
    end
    return steps
end

-- queryCanaryHealth (wave.mjs:356-373).
function M.queryCanaryHealth(S, input)
    mem.writeStr(input.setupPath, input.canaryPath)
    ipc.prepPacket(input.setupPkt, 4 + 65536, 8, {})
    ipc.writeXDesc(input.setupPkt, 8, input.setupPath, #input.canaryPath + 1)
    mem.wr32(input.setupPkt + 0x10, ipc.SFCI)
    mem.wr32(input.setupPkt + 0x18, 7)
    local transport = S.send(input.savedHandle, input.setupPkt, 0x1000)
    if transport ~= 0 then
        return { transport = transport % 4294967296, result = 0xFFFFFFFF, type = -1 }
    end
    local reply = ipc.cmifReply(input.setupPkt)
    local typ = reply.result == 0 and mem.rd32(input.setupPkt + reply.data) or -1
    return { transport = transport % 4294967296, result = reply.result, type = typ }
end

-- ── Frame orchestration (orchestration.js:88-156) ──────────────────────────

function M.buildWaveFrames(plans, REQ, triggerBuf, G)
    local frames = {}
    for i = 1, 13 do
        frames[i] = threads.buildFrame(plans[i + 1 - 1], G, G.valuePool)
    end
    -- (plans is 1-based over roles 0..12; frames[i] is role i-1.)
    local pktBackups = {}
    for i = 1, 13 do
        local bk = mem.allocPage(0x2000)
        mem.copy(bk, REQ[i], 0x1000)
        pktBackups[i] = bk
    end
    return { frames = frames, pktBackups = pktBackups }
end

function M.resetWaveState(S, waveData, REQ, gates, extra)
    mem.fill(gates.block, 0, 0x10000)
    for v = 0, 255 do mem.wr8(gates.valuePool + v, v) end
    for i = 1, 13 do
        mem.copy(REQ[i], waveData.pktBackups[i], 0x1000)
    end
    if extra and extra.packets then
        for _, p in ipairs(extra.packets) do
            mem.copy(p.pkt, p.backup, 0x1000)
        end
    end
    if extra and extra.triggerBuf then
        mem.wr8(extra.triggerBuf, extra.triggerFirstByte or 0x2F)
    end
    for i = 1, 13 do
        mem.copy(waveData.frames[i].buf, waveData.frames[i].backups,
                 threads.WORKER_BUF_SIZE)
    end
end

-- findLastSendIndex / findSendForPacket (orchestration.js:365-380).
function M.findLastSendIndex(plan)
    local last = -1
    for k = 1, #plan do
        if plan[k].fn == "ipc_dispatcher" then last = k end
    end
    return last
end

function M.findSendForPacket(plan, packet)
    for k = 1, #plan do
        if plan[k].fn == "ipc_dispatcher" and plan[k].args[2] == packet then
            return k
        end
    end
    return -1
end

-- ── Wave execution (orchestration.js:165-300) ──────────────────────────────

function M.executeWave(S, frames, scheduling, resources, gates, sendIndices,
                       workerRoles, G)
    local pinCore = scheduling.core
    local workerCount = #workerRoles
    local workers = {}
    local createFailed = false

    for wi = 1, workerCount do
        local role = workerRoles[wi]  -- 0-based role id
        local w = threads.createRawWorker(S, frames[role + 1],
            { priority = scheduling.priority + wi - 1, core = pinCore },
            resources[role + 1], G)
        workers[role + 1] = w
        if w.rc ~= 0 then createFailed = true break end
    end

    local created = 0
    for wi = 1, workerCount do
        local w = workers[workerRoles[wi] + 1]
        if w and w.rc == 0 then created = created + 1 end
    end

    if created < workerCount then
        for wi = 1, workerCount do
            local w = workers[workerRoles[wi] + 1]
            if w and w.rc == 0 and w.handle ~= 0 then
                threads.closeRawThread(S, w.handle)
            end
        end
        return { created = created, pinned = 0, started = 0, done = 0,
                 joined = 0, workerStateSafe = true, workers = workers }
    end

    local pinned = 0
    for wi = 1, workerCount do
        if threads.pinWorkerToCore(S, workers[workerRoles[wi] + 1].handle,
                                   pinCore) == 0 then
            pinned = pinned + 1
        end
    end
    if pinned < workerCount then
        for wi = 1, workerCount do
            threads.closeRawThread(S, workers[workerRoles[wi] + 1].handle)
        end
        return { created = created, pinned = pinned, started = 0, done = 0,
                 joined = 0, workerStateSafe = true, workers = workers }
    end

    local started = 0
    for wi = 1, workerCount do
        if threads.startRawWorker(S, workers[workerRoles[wi] + 1]) == 0 then
            started = started + 1
        end
    end
    if started < workerCount then
        mem.wr8(gates.block, 0)
        S.signal_address(gates.masterGate, 1, 0, 0x7FFFFFFF)
        local safe = true
        for wi = 1, workerCount do
            local role = workerRoles[wi]
            local w = workers[role + 1]
            if w.handle ~= 0 then
                if not w.started then
                    threads.closeRawThread(S, w.handle)
                else
                    local rc = threads.waitRawThread(S, w.handle, 5000000000,
                        resources[role + 1].waitBuf)
                    if rc == 0 then threads.closeRawThread(S, w.handle)
                    else safe = false end
                end
            end
        end
        return { created = created, pinned = pinned, started = started,
                 done = 0, joined = 0, workerStateSafe = safe,
                 workers = workers }
    end

    -- Settle at gates (2 ms), signal, measure.
    S.sleep(2000000)
    local signalResult = tonumber(S.signal_address(gates.masterGate, 1, 0,
                                                   0x7FFFFFFF))
    local waveT0 = tonumber(S.tick())

    local done = 0
    -- The Lua native-call path is much faster than Civ7's call_rop. Its old
    -- 30,000-iteration cap could end polling after ~6 s even while the
    -- 480M-tick deadline still allowed 15-32 s. Keep an absolute safety cap
    -- above that window; the measured tick deadline remains the real limit.
    for _ = 1, 400000 do
        done = 0
        for wi = 1, workerCount do
            local role = workerRoles[wi]
            local si = sendIndices[role + 1]
            if si < 0 then
                done = done + 1
            else
                local hi, lo = threads.readFrameResult(frames[role + 1], si)
                if not threads.isSentinel(hi, lo) then done = done + 1 end
            end
        end
        if done == workerCount then break end
        -- CivSwitch compares raw TICKS against 480000000 (orchestration.js:274).
        if tonumber(S.tick()) - waveT0 > 480000000 then break end
        S.sleep(200000)
    end

    local joined = 0
    local safe = true
    for wi = 1, workerCount do
        local role = workerRoles[wi]
        local rc = threads.waitRawThread(S, workers[role + 1].handle,
            5000000000, resources[role + 1].waitBuf)
        if rc == 0 then
            threads.closeRawThread(S, workers[role + 1].handle)
            joined = joined + 1
        else
            safe = false
        end
    end

    return { created = created, pinned = pinned, started = started,
             done = done, joined = joined, workerStateSafe = safe,
             workers = workers, signalResult = signalResult % 4294967296 }
end

-- ── Timing and overlap analysis (orchestration.js:306-362) ────────────────

function M.collectSpans(frames, sendIndices, roleLabels)
    local spans = {}
    for i = 1, #sendIndices do
        local si = sendIndices[i]
        if si and si >= 0 then
            local phi, plo = threads.readFrameResult(frames[i], si - 1)
            local qhi, qlo = threads.readFrameResult(frames[i], si + 1)
            if not threads.isSentinel(phi, plo) and not threads.isSentinel(qhi, qlo) then
                spans[#spans + 1] = { name = roleLabels[i],
                                      start = phi * 4294967296 + plo,
                                      end_ = qhi * 4294967296 + qlo }
            end
        end
    end
    return spans
end

local function getSpan(spans, name)
    for _, s in ipairs(spans) do if s.name == name then return s end end
    return nil
end

function M.qualifyOverlap(spans, trigSpan, overlapRoles, throughRoles, heldRoles)
    if not trigSpan then
        return { shapeCount = 0, shapeMissing = {}, pendingDuring = {},
                 receiveMarginUs = nil }
    end
    local throughSet, heldSet = {}, {}
    for _, n in ipairs(throughRoles) do throughSet[n] = true end
    for _, n in ipairs(heldRoles) do heldSet[n] = true end

    local shapeMissing = {}
    for _, name in ipairs(overlapRoles) do
        local span = getSpan(spans, name)
        local missing = false
        if not span or not (span.start < trigSpan.start) then
            missing = true
        elseif throughSet[name] then
            missing = not (trigSpan.end_ < span.end_)
        else
            missing = not (trigSpan.start < span.end_)
        end
        if missing then shapeMissing[#shapeMissing + 1] = name end
    end

    local holeSpan = getSpan(spans, "bottleneck")
    local guard1Span = getSpan(spans, "guard1")
    local receiveMarginUs = (holeSpan and guard1Span) and
        M.ticksToUs(holeSpan.end_ - guard1Span.start) or nil
    return { shapeCount = #overlapRoles - #shapeMissing,
             shapeMissing = shapeMissing, receiveMarginUs = receiveMarginUs }
end

function M.checkWindow(gates)
    local rejections = {}
    local ok = true
    local order = { "reservation", "workers-done", "transport", "workers-join",
        "protected", "release-sent", "signal", "trig-span", "shape",
        "margin>=300", "no-abort", "tails", "commit", "read", "paths",
        "pin-shape", "clear-ok", "pre-ok", "heap-restore", "pin-cost",
        "pin-window", "pin-1st", "pre-release" }
    local byname = gates
    for _, name in ipairs(order) do
        local v = byname[name]
        if v == nil then v = false end
        if not v then ok = false rejections[#rejections + 1] = name end
    end
    return { ok = ok, rejections = rejections }
end

return M
