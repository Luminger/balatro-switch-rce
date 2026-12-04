-- fs_analyze.lua — port of CivSwitchFS analyzeWave (helpers/wave.mjs:394-770).
-- The 23 window gates keep their exact CivSwitch names; rejection reasons are
-- the diagnostic that worked in the field and are surfaced per wave/step.
local mem = require("bl.fs_mem")
local ipc = require("bl.fs_ipc")
local wave = require("bl.fs_wave")
local threads = require("bl.fs_threads")
local reservation = require("bl.fs_reservation")

local M = {}

local function canonicalResultCode(result)
    local raw = result % 4294967296
    if raw == 0xFFFFFFFF then return raw end
    return raw % 0x3FFFFF
end

local function resultAt(S, REQ, sendCodes, index)
    if sendCodes[index] ~= 0 then return 0xFFFFFFFF end
    return ipc.cmifReply(REQ[index]).result
end

local function typeAt(S, REQ, sendCodes, index, result)
    if result ~= 0 or sendCodes[index] ~= 0 then return -1 end
    local reply = ipc.cmifReply(REQ[index])
    return mem.rd32(REQ[index] + reply.data)
end

function M.analyzeWave(S, profile, wv, group, createPinThisWave, input)
    -- wv = {wave (executeWave result), waveData, sendIndices, config, REQ, ...}
    local config = input.config
    local REQ = input.REQ
    local frames = input.waveData.frames
    local sendIndices = input.sendIndices
    local w = wv

    local spans = wave.collectSpans(frames, sendIndices, config.roleLabels)
    local trigSpan = nil
    for _, s in ipairs(spans) do
        if s.name == "trigger" then trigSpan = s end
    end
    local overlap = wave.qualifyOverlap(spans, trigSpan, config.overlapRoles,
                                        config.throughRoles, config.heldRoles)

    local scv = mem.rd32(input.gates.sampledCompleted)
    local sev = mem.rd32(input.gates.sampledEarlyHole)
    local ssv = mem.rd32(input.gates.spacingDecision)
    local triggerAborted = scv ~= 0 or sev ~= 0 or ssv ~= 0

    local protectedDone = 0
    for _, role in ipairs(config.protectedRoles) do
        if mem.rd8(input.gates.roleDoneFlags + role) ~= 0 then
            protectedDone = protectedDone + 1
        end
    end

    local pinHandle = input.pinHandle
    local pinFirstWaveQualified = input.pinFirstWaveQualified

    local pinSent = threads.roleSendCode(frames, 10, sendIndices[10]) == 0
    local pinReply
    if pinSent then
        pinReply = ipc.cmifReply(input.pinPkt)
    else
        pinReply = { result = 0xFFFFFFFF, moves = {}, copies = {} }
    end
    local pinShapeOk = pinReply.result == 0 and (not createPinThisWave or
        (#pinReply.copies == 0 and #pinReply.moves == 1))
    if createPinThisWave and pinShapeOk then
        pinHandle = pinReply.moves[1]
    end
    if createPinThisWave and not pinShapeOk then
        for _, h in ipairs(pinReply.moves) do S.close(h) end
        for _, h in ipairs(pinReply.copies) do S.close(h) end
    end

    local clearReply = (threads.roleSendCode(frames, 10, input.clearSendIndex) == 0)
        and ipc.cmifReply(input.clearPkt) or { result = 0xFFFFFFFF }
    local preReply = (threads.roleSendCode(frames, 10, input.preSendIndex) == 0)
        and ipc.cmifReply(input.prePkt) or { result = 0xFFFFFFFF }

    local preStats = nil
    if preReply.result == 0 then
        preStats = {}
        for pi = 0, 15 do
            preStats[pi + 1] = mem.rd64n(input.prePkt + preReply.data + pi * 8)
        end
    end

    local afterStats = reservation.readAllocationCounters(S, input.rootSession,
                                                          input.pktBuf)
    local preReleaseUsed = (group.held and preStats) and
        (group.held[6] - preStats[6]) or nil

    local function probeDurationUs(sendIndex)
        if not sendIndex or sendIndex < 0 then return nil end
        local shi, slo = threads.readFrameResult(frames[10], sendIndex - 1)
        local ehi, elo = threads.readFrameResult(frames[10], sendIndex + 1)
        if threads.isSentinel(shi, slo) or threads.isSentinel(ehi, elo) then
            return nil
        end
        return wave.ticksToUs((ehi * 4294967296 + elo) - (shi * 4294967296 + slo))
    end

    local pinPersistentBytes = (createPinThisWave and afterStats and group.before)
        and (group.before[6] - afterStats[6]) or nil
    local pinCostOk = (not createPinThisWave) or
        (pinPersistentBytes == config.PINNING_ALLOCATION_BYTES)
    local restored = (afterStats and group.before) and
        (math.abs(afterStats[6] +
            (createPinThisWave and config.PINNING_ALLOCATION_BYTES or 0) -
            group.before[6]) <= config.HEAP_JITTER_BYTES) or false

    local sendCodes = {}
    for ci = 1, 13 do
        sendCodes[ci] = threads.roleSendCode(frames, ci, sendIndices[ci])
    end
    local transportOk = 0
    for ci = 1, 13 do
        if sendCodes[ci] == 0 then transportOk = transportOk + 1 end
    end

    local commitResult = resultAt(S, REQ, sendCodes, 1)
    local readResult = resultAt(S, REQ, sendCodes, 2)
    local tailResults = {}
    for i = 3, 6 do tailResults[#tailResults + 1] = resultAt(S, REQ, sendCodes, i) end
    local canaryResult = resultAt(S, REQ, sendCodes, 7)
    local canaryType = typeAt(S, REQ, sendCodes, 7, canaryResult)
    local triggerResult = resultAt(S, REQ, sendCodes, 13)
    local triggerType = typeAt(S, REQ, sendCodes, 13, triggerResult)

    local fillerRoles = {}
    for _, role in ipairs({ 7, 8 }) do
        for _, r in ipairs(config.workerRoles) do
            if r == role then fillerRoles[#fillerRoles + 1] = role end
        end
    end
    local fillerResults = {}
    for _, role in ipairs(fillerRoles) do
        fillerResults[#fillerResults + 1] = resultAt(S, REQ, sendCodes, role + 1)
    end
    local guardResults = { resultAt(S, REQ, sendCodes, 11),
                           resultAt(S, REQ, sendCodes, 12) }

    local health = wave.queryCanaryHealth(S, {
        canaryPath = input.canaryPath, savedHandle = input.savedHandle,
        setupPath = input.setupPath, setupPkt = input.setupPkt })

    -- pin window (canary span vs pin span)
    local chi, clo = threads.readFrameResult(frames[7], sendIndices[7] - 1)
    local chi2, clo2 = threads.readFrameResult(frames[7], sendIndices[7] + 1)
    local phi, plo = threads.readFrameResult(frames[10], input.pinSendIndex - 1)
    local phi2, plo2 = threads.readFrameResult(frames[10], input.pinSendIndex + 1)
    local canaryStart = chi * 4294967296 + clo
    local canaryEnd = chi2 * 4294967296 + clo2
    local pinStart = phi * 4294967296 + plo
    local pinEnd = phi2 * 4294967296 + plo2
    local pinWindowMeasured = createPinThisWave and
        not threads.isSentinel(chi, clo) and not threads.isSentinel(chi2, clo2) and
        not threads.isSentinel(phi, plo) and not threads.isSentinel(phi2, plo2)
    local pinWindowOk = pinWindowMeasured and canaryStart < pinStart and
                        pinEnd < canaryEnd

    if createPinThisWave then
        pinFirstWaveQualified = pinShapeOk and pinWindowOk and pinCostOk and restored
    end

    local changedPaths = {}
    if canaryResult ~= 0 or canaryType ~= 1 then changedPaths[#changedPaths + 1] = "canary" end
    for fi = 1, #fillerResults do
        if canonicalResultCode(fillerResults[fi]) ~= 0x202 then
            changedPaths[#changedPaths + 1] = config.roleLabels[fillerRoles[fi] + 1]
        end
    end
    for gi = 1, 2 do
        if canonicalResultCode(guardResults[gi]) ~= 0x202 then
            changedPaths[#changedPaths + 1] = "guard" .. (gi - 1)
        end
    end

    local selectedMarker = triggerResult == 0 and triggerType == 1
    local observedCanaryRedirect = canaryResult == 0 and canaryType == 0 and
        #changedPaths == 1 and changedPaths[1] == "canary"
    local canaryRedirect = observedCanaryRedirect

    local tailsExpected = true
    for _, r in ipairs(tailResults) do
        if r == 0xFFFFFFFF or (r % 0x3FFFFF) ~= 0x00320002 then
            tailsExpected = false break
        end
    end

    local reservationExpected = group.reserved == 59 and #group.failures == 0 and
                                group.outer ~= 0
    local releaseWasSent = sendCodes[10] == 0
    local isPositiveProfile = profile == "positive" or
                              profile:sub(1, 5) == "cache"

    local pathsExpected = true
    for _, r in ipairs(fillerResults) do
        local c = canonicalResultCode(r)
        if not (c == 0x202 or (isPositiveProfile and c == 0x2EEA02)) then
            pathsExpected = false
        end
    end
    for _, r in ipairs(guardResults) do
        if canonicalResultCode(r) ~= 0x202 then pathsExpected = false end
    end

    local wgate = wave.checkWindow({
        reservation = reservationExpected,
        ["workers-done"] = w.done == config.WORKER_COUNT,
        transport = transportOk == config.WORKER_COUNT,
        ["workers-join"] = w.joined == config.WORKER_COUNT,
        protected = protectedDone == #config.protectedRoles,
        ["release-sent"] = releaseWasSent,
        signal = w.signalResult == 0,
        ["trig-span"] = trigSpan ~= nil,
        shape = overlap.shapeCount == config.OVERLAP_COUNT,
        ["margin>=300"] = overlap.receiveMarginUs ~= nil and
                          overlap.receiveMarginUs >= 300,
        ["no-abort"] = not triggerAborted,
        tails = tailsExpected,
        commit = commitResult == 0,
        read = readResult == 0,
        paths = pathsExpected,
        ["pin-shape"] = pinShapeOk,
        ["clear-ok"] = clearReply.result == 0,
        ["pre-ok"] = preReply.result == 0,
        ["heap-restore"] = restored,
        ["pin-cost"] = pinCostOk,
        ["pin-window"] = (not createPinThisWave) or pinWindowOk,
        ["pin-1st"] = pinFirstWaveQualified,
        ["pre-release"] = preReleaseUsed ~= nil and
                          preReleaseUsed >= config.WINDOW_MINIMUM_CACHE_HELD,
    })

    local window = wgate.ok

    local postCanaryHealthy = health.transport == 0 and health.result == 0 and
                              health.type == 1
    local triggerCanonical = triggerResult % 0x3FFFFF

    -- role timings relative to trigger span
    local roleTimings = {}
    if trigSpan then
        for i = 1, 13 do
            local si = sendIndices[i]
            if si and si >= 0 then
                local shi, slo = threads.readFrameResult(frames[i], si - 1)
                local ehi, elo = threads.readFrameResult(frames[i], si + 1)
                if not threads.isSentinel(shi, slo) and not threads.isSentinel(ehi, elo) then
                    local st = shi * 4294967296 + slo
                    local en = ehi * 4294967296 + elo
                    roleTimings[config.roleLabels[i]] = {
                        relStartUs = wave.ticksToUs(st - trigSpan.start),
                        relEndUs = wave.ticksToUs(en - trigSpan.start),
                        durationUs = wave.ticksToUs(en - st) }
                end
            end
        end
    end

    return {
        shape = overlap.shapeCount,
        shapeMissing = overlap.shapeMissing,
        margin = overlap.receiveMarginUs and
            ("%.0f"):format(overlap.receiveMarginUs) or nil,
        marginUsRaw = overlap.receiveMarginUs,
        marginSlackUs = overlap.receiveMarginUs and
            (overlap.receiveMarginUs - 300) or nil,
        preReleaseSlackBytes = preReleaseUsed and
            (preReleaseUsed - config.WINDOW_MINIMUM_CACHE_HELD) or nil,
        window = window,
        rejections = wgate.rejections,
        sendCodes = sendCodes,
        cacheCounter5 = {
            before = group.before and group.before[6] or nil,
            held = group.held and group.held[6] or nil,
            pre = preStats and preStats[6] or nil,
            after = afterStats and afterStats[6] or nil },
        counterVector = { before = group.before, held = group.held,
                          pre = preStats, after = afterStats },
        w9Probes = {
            pinUs = probeDurationUs(input.pinSendIndex),
            clearUs = probeDurationUs(input.clearSendIndex),
            preUs = probeDurationUs(input.preSendIndex) },
        commitResult = commitResult,
        readResult = readResult,
        tailResults = tailResults,
        roleTimings = roleTimings,
        canaryType = canaryType,
        canaryResult = canaryResult,
        triggerType = triggerType,
        selectedMarker = selectedMarker,
        observedCanaryRedirect = observedCanaryRedirect,
        postCanaryHealth = { transport = health.transport,
                             result = health.result, type = health.type,
                             healthy = postCanaryHealthy },
        guardSamples = { completed = scv, earlyHole = sev, spacing = ssv },
        pathReplyResults = {
            filler0 = fillerResults[1], filler1 = fillerResults[2],
            guard0 = guardResults[1], guard1 = guardResults[2] },
        canaryRedirect = profile == "positive" and window and canaryRedirect and
                         postCanaryHealthy,
        extentQualified = profile == "extent-present" and window and
            selectedMarker and canaryResult == 0 and canaryType == 1 and
            postCanaryHealthy,
        negativeControl = profile == "negative" and window and
            (not triggerAborted) and triggerCanonical == 0x2EEC02 and
            canaryResult == 0 and canaryType == 1 and postCanaryHealthy,
        abortControl = triggerAborted and scv == 1 and
            triggerCanonical == input.abortControlCanonical and
            canaryResult == 0 and canaryType == 1 and postCanaryHealthy,
        abortHoleControl = triggerAborted and sev == 1 and ssv == 1 and
            triggerCanonical == input.abortControlCanonical and
            canaryResult == 0 and canaryType == 1 and postCanaryHealthy,
        changedPaths = changedPaths,
        preReleaseUsed = preReleaseUsed,
        triggerAborted = triggerAborted,
        triggerResult = triggerResult,
        triggerCanonical = triggerCanonical,
        pinHandle = pinHandle,
        pinFirstWaveQualified = pinFirstWaveQualified,
        pinDiagnostics = {
            created = createPinThisWave, result = pinReply.result,
            moves = #pinReply.moves, copies = #pinReply.copies,
            persistentBytes = pinPersistentBytes,
            expectedBytes = config.PINNING_ALLOCATION_BYTES,
            shapeOk = pinShapeOk, costOk = pinCostOk,
            windowMeasured = pinWindowMeasured, windowOk = pinWindowOk,
            restored = restored },
    }
end

return M
