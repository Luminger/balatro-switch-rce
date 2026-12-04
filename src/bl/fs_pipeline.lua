-- fs_pipeline.lua — port of CivSwitchFS steps/campaign.mjs (S11),
-- steps/alias.mjs (S13-S14), steps/discovery.mjs (S15-S18) and
-- steps/cleanup.mjs (S19-S22). The complete state machine, verdicts and
-- rejection counters of the original, adapted to the Lua modules.
local mem = require("bl.fs_mem")
local ipc = require("bl.fs_ipc")
local wave = require("bl.fs_wave")
local analyze = require("bl.fs_analyze")
local threads = require("bl.fs_threads")
local reservation = require("bl.fs_reservation")
local cache = require("bl.fs_cache")
local scan = require("bl.fs_scan")
local discovery = require("bl.fs_discovery")
local planmod = require("bl.fs_plan")

local CP = planmod.CP
local M = {}

-- ── S11: canary campaign (campaign.mjs:28-403) ─────────────────────────────

function M.runControlWaveLoop(S, st)
    local config = st.config
    local canaryQualified = false
    local workerStateSafe = true
    local nextProfile = "abort-control"
    local pinFirstWaveQualified = false
    local pinHandle = st.pinHandle or 0
    local wavesStarted, wavesJoined = 0, 0
    local abortControlPassed, abortHoleControlPassed = false, false
    local extentQualified, negativeControlPassed = false, false
    local stoppedByUser = false
    local workflowStopReason = nil
    local profileCounts = {}
    local positiveWindows, positiveWindowFlips = 0, 0
    local positiveObservedRedirects, positiveOutsideWindowFlips = 0, 0
    local positiveQualifiedFlips, positiveHealthFailures = 0, 0
    local positiveGateFailures = {}
    local pinQualificationDiagnostics = nil
    local shouldStop = st.shouldStop

    local dirtyWriteBuf = mem.allocPage(config.DIRTY_FILE_SIZE + 0x2000)
    mem.fill(dirtyWriteBuf, 0x66, config.DIRTY_FILE_SIZE)
    local dirtyWritePkt = mem.allocPage(0x2000)

    local attempt = 0
    while attempt < config.MAX_CONTROL_WAVES do
        attempt = attempt + 1
        if shouldStop and shouldStop() then
            stoppedByUser = true
            workflowStopReason = "stopped-by-user"
            break
        end
        if canaryQualified then break end
        local profile = nextProfile

        if not ipc.writeDirtyData(S, st.savedHandle, st.dirtyFilePath,
                config.DIRTY_FILE_SIZE, dirtyWriteBuf, dirtyWritePkt) then
            workflowStopReason = "dirty-write-failed-at-wave-" .. attempt
            break
        end

        wave.resetWaveState(S, st.waveData, st.REQ, st.gates, st.waveExtra)

        if profile == "abort-control" then mem.wr32(st.gates.completedFlag, 1) end
        if profile == "abort-hole-control" then
            mem.wr32(st.gates.bottleneckFinished, 1)
        end
        local profileSetup = wave.configureProfile(profile, {
            config = config, REQ = st.REQ, SCRATCH_DIR = st.SCRATCH_DIR,
            extentTotal = st.extentTotal, fragmentBufs = st.fragmentBufs,
            segments = st.segments, selectedDir = st.selectedDir,
            triggerBuf = st.triggerBuf })
        if not profileSetup.configured then
            workflowStopReason = "profile-setup-failed-" .. profile
            break
        end

        local group = reservation.openReservationGroup(S, st.rootSession,
                                                       st.pktBuf, 59)
        if not group.ok then
            workflowStopReason = "reservation-failed-at-wave-" .. attempt
            break
        end

        ipc.prepPacket(st.REQ[10], 4, 8, {})
        mem.wr8(st.REQ[10] + 0x10, 2)
        mem.wr32(st.REQ[10] + 0x14, group.outer)
        mem.wr32(st.REQ[10] + 0x1C, 0)
        mem.wr64(threads.frameArgSlot(st.waveData.frames[10],
            st.sendIndices[10], 0), group.session)
        local extentProfile = (profile == "extent-absent" or
                               profile == "extent-present")
        mem.wr64(threads.frameArgSlot(st.waveData.frames[13],
            st.sendIndices[13], 0),
            extentProfile and st.extentTriggerHandle or st.triggerHandle)

        local createPinThisWave = pinHandle == 0
        mem.wr32(st.pinPkt + 0x18, createPinThisWave and 200 or 1009)

        local w = wave.executeWave(S, st.waveData.frames, st.rawScheduling,
            st.workerResources, st.gates, st.sendIndices, config.workerRoles,
            st.G)
        if w.started == config.WORKER_COUNT then wavesStarted = wavesStarted + 1 end

        if w.created < config.WORKER_COUNT or w.pinned < config.WORKER_COUNT or
           w.started < config.WORKER_COUNT then
            if w.created == config.WORKER_COUNT and
               w.pinned < config.WORKER_COUNT then
                workflowStopReason = "worker-pinning-failed-at-wave-" .. attempt
            else
                workflowStopReason = "worker-start-failed-at-wave-" .. attempt
            end
            workerStateSafe = w.workerStateSafe == true
            if workerStateSafe then
                local relCode = threads.roleSendCode(st.waveData.frames, 10,
                                                     st.sendIndices[10])
                reservation.closeReservationGroup(S, group,
                    w.created < config.WORKER_COUNT or relCode ~= 0,
                    st.pktBuf)
            else
                st.unsafeReservationGroup = group -- live worker may use it
            end
            break
        end
        if w.joined < config.WORKER_COUNT then
            workflowStopReason = "worker-join-failed-at-wave-" .. attempt
            workerStateSafe = false
            st.unsafeReservationGroup = group -- no handle close while live
            break
        end
        wavesJoined = wavesJoined + 1

        st.pinHandle = pinHandle
        st.pinFirstWaveQualified = pinFirstWaveQualified
        local wResult = analyze.analyzeWave(S, profile,
            { done = w.done, joined = w.joined, signalResult = w.signalResult },
            group, createPinThisWave, st)
        pinHandle = wResult.pinHandle
        pinFirstWaveQualified = wResult.pinFirstWaveQualified
        st.pinHandle = pinHandle
        st.pinFirstWaveQualified = pinFirstWaveQualified
        if createPinThisWave then
            pinQualificationDiagnostics = wResult.pinDiagnostics
        end

        profileCounts[profile] = (profileCounts[profile] or 0) + 1
        if profile == "positive" then
            if wResult.observedCanaryRedirect then
                positiveObservedRedirects = positiveObservedRedirects + 1
                if wResult.window then
                    positiveWindowFlips = positiveWindowFlips + 1
                else
                    positiveOutsideWindowFlips = positiveOutsideWindowFlips + 1
                end
            end
            if wResult.window then positiveWindows = positiveWindows + 1 end
            if wResult.canaryRedirect then
                positiveQualifiedFlips = positiveQualifiedFlips + 1
            end
            if not wResult.postCanaryHealth.healthy then
                positiveHealthFailures = positiveHealthFailures + 1
            end
            for _, r in ipairs(wResult.rejections) do
                positiveGateFailures[r] = (positiveGateFailures[r] or 0) + 1
            end
        end

        local releaseWasSent = threads.roleSendCode(st.waveData.frames, 10,
                                                    st.sendIndices[10]) == 0
        reservation.closeReservationGroup(S, group, not releaseWasSent, st.pktBuf)

        if profile == "abort-control" then
            abortControlPassed = pinFirstWaveQualified and wResult.abortControl
            if not pinFirstWaveQualified and pinHandle ~= 0 then
                S.close(pinHandle) pinHandle = 0
            end
            nextProfile = abortControlPassed and "abort-hole-control"
                          or "abort-control"
        elseif profile == "abort-hole-control" then
            abortHoleControlPassed = wResult.abortHoleControl
            nextProfile = abortHoleControlPassed and "extent-absent"
                          or "abort-hole-control"
        elseif profile == "extent-absent" then
            nextProfile = "extent-present"
        elseif profile == "extent-present" then
            extentQualified = wResult.extentQualified
            nextProfile = extentQualified and "negative" or "extent-present"
        elseif profile == "negative" then
            negativeControlPassed = wResult.negativeControl
            nextProfile = negativeControlPassed and "positive" or "negative"
        elseif profile == "positive" then
            canaryQualified = wResult.canaryRedirect
            nextProfile = "positive"
        end

        if shouldStop and shouldStop() then
            stoppedByUser = true
            workflowStopReason = "stopped-by-user"
            break
        end
    end

    local controlsQualified = pinFirstWaveQualified and abortControlPassed and
        abortHoleControlPassed and extentQualified and negativeControlPassed
    local campaignState
    if not workerStateSafe then campaignState = "worker-unsafe"
    elseif positiveHealthFailures > 0 then campaignState = "post-health-failure"
    elseif stoppedByUser then campaignState = "user-stopped"
    elseif canaryQualified then campaignState = "flip-qualified"
    elseif controlsQualified and positiveWindows > 0 then
        campaignState = "window-valid-no-flip"
    elseif controlsQualified and positiveOutsideWindowFlips > 0 then
        campaignState = "raw-flip-outside-window"
    elseif controlsQualified then campaignState = "no-qualified-positive-window"
    else campaignState = "controls-incomplete" end

    return { ok = true, canaryQualified = canaryQualified,
        dirtyWriteBuf = dirtyWriteBuf, dirtyWritePkt = dirtyWritePkt,
        pinFirstWaveQualified = pinFirstWaveQualified, pinHandle = pinHandle,
        wavesJoined = wavesJoined, wavesStarted = wavesStarted,
        workerStateSafe = workerStateSafe, campaignState = campaignState,
        controlsQualified = controlsQualified, stoppedByUser = stoppedByUser,
        workflowStopReason = workflowStopReason, profileCounts = profileCounts,
        positiveAttempts = profileCounts.positive or 0,
        positiveWindows = positiveWindows,
        positiveWindowFlips = positiveWindowFlips,
        positiveObservedRedirects = positiveObservedRedirects,
        positiveOutsideWindowFlips = positiveOutsideWindowFlips,
        positiveQualifiedFlips = positiveQualifiedFlips,
        positiveHealthFailures = positiveHealthFailures,
        positiveGateFailures = positiveGateFailures,
        pinQualificationDiagnostics = pinQualificationDiagnostics }
end

-- ── S13: post-canary candidate (alias.mjs:113-218) ────────────────────────

function M.preparePostCanaryCandidate(S, st)
    local config = st.config
    local candidateHandle, primeHex = 0, nil
    local failureReason = nil
    local canaryQualified = st.canaryQualified
    local controlHex, aliasControlHex = "", ""
    local preGroup = nil

    if canaryQualified and st.workerStateSafe then
        local controlBuf = mem.allocPage(config.CONTROL_SIZE + 0x2000)
        mem.fill(controlBuf, 0xA5, config.CONTROL_SIZE)
        local controlRead = ipc.ipcStorageRead(S, st.storageHandle, 0,
            config.CONTROL_SIZE, controlBuf)
        if controlRead.error == 0 then
            controlHex = mem.readHexBytes(controlBuf, 16)
        end
        local aliasBuf = mem.allocPage(0x1000)
        mem.fill(aliasBuf, 0xA5, 16)
        local aliasRead = ipc.ipcStorageRead(S, st.storageHandle,
            config.ALIAS_OFFSET, 16, aliasBuf)
        if aliasRead.error == 0 then
            aliasControlHex = mem.readHexBytes(aliasBuf, 16)
        end
        if not (controlHex ~= "" and aliasControlHex ~= "" and
                controlHex ~= aliasControlHex) then
            failureReason = (controlHex == "" or aliasControlHex == "") and
                "baseline-control-read-failed" or "baseline-offsets-not-distinct"
            canaryQualified = false
        end
    end

    if st.usePreReservation and canaryQualified and st.workerStateSafe then
        preGroup = reservation.openReservationGroup(S, st.rootSession,
                                                    st.pktBuf, 59)
        if not preGroup.ok then
            failureReason = "pre-reservation-failed"
            canaryQualified = false
            preGroup = nil
        end
    end

    if canaryQualified and st.workerStateSafe then
        local countersBefore = reservation.readAllocationCounters(S,
            st.rootSession, st.pktBuf)
        local beforeHeap = countersBefore and countersBefore[6] or nil
        candidateHandle = ipc.openContentStorage(S, st.rootSession)
        if candidateHandle == 0 then
            failureReason = "candidate-storage-open-failed"
        else
            local primeBuf = mem.allocPage(0x1000)
            mem.fill(primeBuf, 0xA5, 16)
            local primeRead = ipc.ipcStorageRead(S, candidateHandle, 0, 16,
                                                 primeBuf)
            if primeRead.error == 0 then
                primeHex = mem.readHexBytes(primeBuf, 16)
            end
            if not primeHex then
                failureReason = "candidate-prime-read-failed"
            elseif primeHex ~= controlHex then
                failureReason = "candidate-prime-mismatch"
            end
            local countersAfter = reservation.readAllocationCounters(S,
                st.rootSession, st.pktBuf)
            local afterHeap = countersAfter and countersAfter[6] or nil
            local allocCost = (beforeHeap and afterHeap) and
                (beforeHeap - afterHeap) or nil
            if preGroup and allocCost and allocCost >= 0 then
                preGroup.before[6] = preGroup.before[6] - allocCost
                preGroup.held[6] = preGroup.held[6] - allocCost
            elseif preGroup then
                failureReason = failureReason or
                    "pre-reservation-accounting-unavailable"
                if st.workerStateSafe then
                    reservation.closeReservationGroup(S, preGroup, true,
                        st.pktBuf)
                    preGroup = nil
                else
                    st.unsafeReservationGroup = preGroup
                end
            end
        end
    end

    if not st.workerStateSafe then
        failureReason = "worker-state-unsafe"
    elseif not failureReason and not canaryQualified then
        failureReason = "canary-not-qualified"
    end
    if failureReason and preGroup then
        if st.workerStateSafe then
            reservation.closeReservationGroup(S, preGroup, true, st.pktBuf)
            preGroup = nil
        else
            st.unsafeReservationGroup = preGroup
        end
    end

    return { ok = true, canaryQualified = canaryQualified,
        candidateHandle = candidateHandle, primeHex = primeHex,
        aliasControlHex = aliasControlHex, preGroup = preGroup,
        failureReason = failureReason }
end

-- ── S14: alias installation (alias.mjs:220-619) ───────────────────────────

function M.installCacheAlias(S, st)
    local config = st.config
    local aliasInstalled, copyStepsCompleted, copyWavesTotal = false, 0, 0
    local copyFailureReason, stoppedByUser = nil, false
    local copyStepFailures, copyFailureCounts = {}, {}
    local wavesJoined, wavesStarted = st.wavesJoined or 0, st.wavesStarted or 0
    local workerStateSafe = st.workerStateSafe ~= false
    local candidateCacheNeedsRetirement = false
    local shouldStop = st.shouldStop
    if shouldStop and shouldStop() then stoppedByUser = true end

    local function note(reason)
        copyFailureCounts[reason] = (copyFailureCounts[reason] or 0) + 1
    end

    if stoppedByUser then copyFailureReason = "stopped-by-user"
    elseif not st.canaryQualified then copyFailureReason = "canary-not-qualified"
    elseif not workerStateSafe then copyFailureReason = "worker-state-unsafe"
    elseif st.candidateHandle == 0 then
        copyFailureReason = "candidate-storage-unavailable"
    elseif not st.primeHex then
        copyFailureReason = "candidate-prime-read-unavailable" end

    if st.canaryQualified and workerStateSafe and st.candidateHandle ~= 0 and
       st.primeHex and not stoppedByUser then
        local steps = wave.nulWrites(config.CACHE_ALIAS_PREFIX)
        if #steps ~= 7 then
            copyFailureReason = "invalid-copy-plan"
            note("invalid-copy-plan")
        else
            local allStepsOk = true
            candidateCacheNeedsRetirement = true
            local preGroup = st.preGroup

            for stepIdx = 1, #steps do
                if stoppedByUser or (shouldStop and shouldStop()) then break end
                local step = steps[stepIdx]
                local stepConfirmed = false
                local stepAttempts, stepWindowFail = 0, 0
                local stepPreLow, stepPathMiss = 0, 0
                local stepGateFailures, stepShapeMissing = {}, {}
                local stepPathReplyFailures = {}
                local stepMinMarginUs, stepMaxMarginUs = nil, nil
                local stepMinLowCacheUsed, stepMaxLowCacheUsed = nil, nil
                local stepHardFailure = nil

                for waveAttempt = 1, config.MAX_CACHE_WAVES_PER_STEP do
                    if stoppedByUser or (shouldStop and shouldStop()) then
                        break
                    end
                    stepAttempts = stepAttempts + 1
                    if not ipc.writeDirtyData(S, st.savedHandle,
                            st.dirtyFilePath, config.DIRTY_FILE_SIZE,
                            st.dirtyWriteBuf, st.dirtyWritePkt) then
                        stepHardFailure = "dirty-write-failed"
                        note(stepHardFailure)
                        allStepsOk = false break
                    end
                    wave.resetWaveState(S, st.waveData, st.REQ, st.gates,
                                        st.waveExtra)
                    local payloadSetup = wave.configurePayload(step.bytes, {
                        config = config, REQ = st.REQ,
                        fragmentBufs = st.fragmentBufs,
                        triggerBuf = st.triggerBuf })
                    if not payloadSetup.configured then
                        stepHardFailure = "payload-setup-failed"
                        note(stepHardFailure)
                        allStepsOk = false break
                    end

                    local group = preGroup or reservation.openReservationGroup(
                        S, st.rootSession, st.pktBuf, 59)
                    if preGroup then preGroup = nil end
                    if not group.ok then
                        stepHardFailure = "reservation-failed"
                        note(stepHardFailure)
                        allStepsOk = false break
                    end

                    ipc.prepPacket(st.REQ[10], 4, 8, {})
                    mem.wr8(st.REQ[10] + 0x10, 2)
                    mem.wr32(st.REQ[10] + 0x14, group.outer)
                    mem.wr32(st.REQ[10] + 0x1C, 0)
                    mem.wr64(threads.frameArgSlot(st.waveData.frames[10],
                        st.sendIndices[10], 0), group.session)
                    mem.wr64(threads.frameArgSlot(st.waveData.frames[13],
                        st.sendIndices[13], 0), st.triggerHandle)
                    mem.wr32(st.pinPkt + 0x18, 1009)

                    local w = wave.executeWave(S, st.waveData.frames,
                        st.rawScheduling, st.workerResources, st.gates,
                        st.sendIndices, config.workerRoles, st.G)
                    if w.started == config.WORKER_COUNT then
                        wavesStarted = wavesStarted + 1
                    end
                    if w.created < config.WORKER_COUNT or
                       w.pinned < config.WORKER_COUNT or
                       w.started < config.WORKER_COUNT then
                        workerStateSafe = w.workerStateSafe == true
                        if workerStateSafe then
                            local relCode = threads.roleSendCode(
                                st.waveData.frames, 10, st.sendIndices[10])
                            reservation.closeReservationGroup(S, group,
                                w.created < config.WORKER_COUNT or relCode ~= 0,
                                st.pktBuf)
                        else
                            st.unsafeReservationGroup = group
                        end
                        if w.created == config.WORKER_COUNT and
                           w.pinned < config.WORKER_COUNT then
                            stepHardFailure = "worker-pinning-failed"
                        else
                            stepHardFailure = "worker-start-failed"
                        end
                        note(stepHardFailure)
                        allStepsOk = false break
                    end
                    if w.joined < config.WORKER_COUNT then
                        workerStateSafe = false
                        st.unsafeReservationGroup = group
                        stepHardFailure = "worker-join-failed"
                        note(stepHardFailure)
                        allStepsOk = false break
                    end
                    wavesJoined = wavesJoined + 1

                    local wResult = analyze.analyzeWave(S, "cache-" ..
                        (stepIdx - 1),
                        { done = w.done, joined = w.joined,
                          signalResult = w.signalResult },
                        group, false, st)
                    local releaseWasSent = threads.roleSendCode(
                        st.waveData.frames, 10, st.sendIndices[10]) == 0
                    reservation.closeReservationGroup(S, group,
                        not releaseWasSent, st.pktBuf)
                    copyWavesTotal = copyWavesTotal + 1

                    if wResult.marginUsRaw then
                        stepMinMarginUs = math.min(stepMinMarginUs or
                            math.huge, wResult.marginUsRaw)
                        stepMaxMarginUs = math.max(stepMaxMarginUs or
                            -math.huge, wResult.marginUsRaw)
                    end
                    if not wResult.window then
                        stepWindowFail = stepWindowFail + 1
                        for _, g in ipairs(wResult.rejections) do
                            stepGateFailures[g] = (stepGateFailures[g] or 0) + 1
                        end
                        for _, r in ipairs(wResult.shapeMissing) do
                            stepShapeMissing[r] = (stepShapeMissing[r] or 0) + 1
                        end
                    end
                    local pr = wResult.pathReplyResults or {}
                    for _, key in ipairs({ "filler0", "filler1", "guard0",
                                           "guard1" }) do
                        local code = pr[key]
                        if code ~= nil then
                            local canonical = (code % 4294967296 == 0xFFFFFFFF)
                                and code or (code % 4294967296) % 0x3FFFFF
                            if canonical ~= 0x202 then
                                local fk = ("%s/0x%x"):format(key, canonical)
                                stepPathReplyFailures[fk] =
                                    (stepPathReplyFailures[fk] or 0) + 1
                            end
                        end
                    end

                    local accepted = wResult.window and
                        wResult.preReleaseUsed ~= nil and
                        wResult.preReleaseUsed >= config.FIELD_MINIMUM_CACHE_HELD and
                        #wResult.changedPaths == 0
                    if not accepted then
                        if not wResult.window then
                            stepWindowFail = stepWindowFail + 1
                            note("window-not-qualified")
                        elseif wResult.preReleaseUsed == nil or
                               wResult.preReleaseUsed <
                               config.FIELD_MINIMUM_CACHE_HELD then
                            stepPreLow = stepPreLow + 1
                            note("pre-release-below-minimum")
                            stepMinLowCacheUsed = math.min(
                                stepMinLowCacheUsed or math.huge,
                                wResult.preReleaseUsed or math.huge)
                            stepMaxLowCacheUsed = math.max(
                                stepMaxLowCacheUsed or -math.huge,
                                wResult.preReleaseUsed or -math.huge)
                        elseif #wResult.changedPaths > 0 then
                            stepPathMiss = stepPathMiss + 1
                            note("path-mismatch")
                        end
                    else
                        stepConfirmed = true
                        candidateCacheNeedsRetirement = true
                    end
                    if stepConfirmed then break end
                end

                if stoppedByUser and not stepConfirmed then
                    allStepsOk = false break
                end
                if not allStepsOk or not stepConfirmed then
                    local reason = stepHardFailure or
                        (stepWindowFail > 0 and "window-not-qualified") or
                        (stepPreLow > 0 and "pre-release-below-minimum") or
                        (stepPathMiss > 0 and "path-mismatch") or
                        "copy-attempts-exhausted"
                    if not stepHardFailure then note("copy-attempts-exhausted") end
                    copyFailureReason = reason
                    copyStepFailures[#copyStepFailures + 1] = {
                        step = stepIdx, attempts = stepAttempts,
                        windowRejects = stepWindowFail,
                        preReleaseRejects = stepPreLow,
                        pathMismatches = stepPathMiss, reason = reason }
                    allStepsOk = false break
                end
                copyStepsCompleted = copyStepsCompleted + 1
            end
            if shouldStop and shouldStop() then
                stoppedByUser = true
                copyFailureReason = "stopped-by-user"
            end
            aliasInstalled = allStepsOk and not stoppedByUser
            if preGroup and workerStateSafe then
                reservation.closeReservationGroup(S, preGroup, true, st.pktBuf)
            elseif preGroup then
                st.unsafePreGroup = preGroup
            end
        end
    end

    return { ok = true, aliasInstalled = aliasInstalled,
        candidateCacheNeedsRetirement = candidateCacheNeedsRetirement,
        copyStepsCompleted = copyStepsCompleted,
        copyWavesTotal = copyWavesTotal,
        copyFailureReason = copyFailureReason,
        copyFailureCounts = copyFailureCounts,
        copyStepFailures = copyStepFailures,
        wavesJoined = wavesJoined, wavesStarted = wavesStarted,
        workerStateSafe = workerStateSafe, stoppedByUser = stoppedByUser }
end

-- ── S15-S17: neighbors + pointer scan (steps/discovery.mjs:18-322) ────────

function M.prepareReleaseNeighbors(S, st)
    local MAX_EXTRA_NEIGHBORS, PRIME_BLOCKS = 8, 16
    local eligible = st.candidateHandle ~= 0 and
        (st.aliasInstalled or (st.copyStepsCompleted or 0) > 0)
    local extraStorages = {}
    local failureReason = nil
    if not eligible then
        return { ok = true, eligible = false, extraStorages = extraStorages,
                 attemptedStorages = 0, expectedStorages = MAX_EXTRA_NEIGHBORS,
                 failureReason = nil }
    end
    local extraPrimeBuf = mem.allocPage(0x1000)
    local attempted = 0
    for ei = 1, MAX_EXTRA_NEIGHBORS do
        attempted = attempted + 1
        local eh = ipc.openContentStorage(S, st.rootSession)
        if eh == 0 then
            failureReason = "storage-open-failed-at-" .. ei
            break
        end
        local primeOk = true
        for pi = 0, PRIME_BLOCKS - 1 do
            local er = ipc.ipcStorageRead(S, eh,
                pi * st.config.CONTROL_SIZE, 16, extraPrimeBuf)
            if er.error ~= 0 then
                failureReason = "prime-read-failed-at-" .. ei
                primeOk = false break
            end
        end
        if not primeOk then S.close(eh) break end
        extraStorages[#extraStorages + 1] = eh
    end
    return { ok = true, eligible = true, extraStorages = extraStorages,
             attemptedStorages = attempted,
             expectedStorages = MAX_EXTRA_NEIGHBORS,
             failureReason = failureReason }
end

function M.captureReleaseBaseline(S, st)
    local config = st.config
    local previousBuffer = mem.allocPage(config.CACHE_READ_SIZE + 0x2000)
    local currentBuffer = mem.allocPage(config.CACHE_READ_SIZE + 0x2000)
    mem.fill(previousBuffer, 0xA5, config.CACHE_READ_SIZE)
    local read0 = ipc.ipcStorageRead(S, st.candidateHandle, config.ALIAS_OFFSET,
        config.CACHE_READ_SIZE, previousBuffer)
    local prevEnd, prefix0Ok, snapshotOk = config.CACHE_READ_SIZE, false, false
    local prefix0 = "unread"
    if read0.error == 0 then
        prefix0 = mem.readHexBytes(previousBuffer, 16)
        prefix0Ok = prefix0 == st.primeHex
        if mem.readHexBytes(previousBuffer + config.CACHE_READ_SIZE - 16, 16) ==
           "a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5" then
            local lo, hi = config.CONTROL_SIZE, config.CACHE_READ_SIZE
            while lo < hi do
                local mid = math.floor((lo + hi) / 2 / 8) * 8
                if mem.rd64n(previousBuffer + mid) == 0xA5A5A5A5A5A5A5A5 then
                    hi = mid
                else
                    lo = mid + 8
                end
            end
            prevEnd = lo
        end
        snapshotOk = prefix0Ok and prevEnd >= config.CONTROL_SIZE * 2
    end
    return { ok = true, previousBuffer = previousBuffer,
             currentBuffer = currentBuffer, prevEnd = prevEnd,
             snapshotOk = snapshotOk, readError = read0.error,
             prefixMatches = prefix0Ok }
end

local function scanSnapshotChanges(bufPrev, bufCur, prevEnd, config, primeHex)
    local prefixN = mem.readHexBytes(bufCur, 16)
    local curEnd = config.CACHE_READ_SIZE
    if mem.readHexBytes(bufCur + config.CACHE_READ_SIZE - 16, 16) ==
       "a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5" then
        local lo, hi = config.CONTROL_SIZE, config.CACHE_READ_SIZE
        while lo < hi do
            local mid = math.floor((lo + hi) / 2 / 8) * 8
            if mem.rd64n(bufCur + mid) == 0xA5A5A5A5A5A5A5A5 then hi = mid
            else lo = mid + 8 end
        end
        curEnd = lo
    end
    local effectiveEnd = math.min(prevEnd, curEnd)
    local candidates = {}
    local changed, clCount = 0, 0
    local off = config.CONTROL_SIZE
    while off + config.CONTROL_SIZE <= effectiveEnd do
        local prevHead = mem.rd64n(bufPrev + off)
        local curHead = mem.rd64n(bufCur + off)
        if prevHead ~= curHead then
            changed = changed + 1
            local tailMatch = true
            local t = 8
            while t < config.CONTROL_SIZE do
                if mem.rd64n(bufPrev + off + t) ~= mem.rd64n(bufCur + off + t) then
                    tailMatch = false break
                end
                t = t + 8
            end
            if tailMatch then clCount = clCount + 1 end
            local isPtr = curHead >= 0x100000000 and curHead < 2 ^ 39
            local isAligned = isPtr and curHead % 0x4000 == 0
            local low24ok = isPtr and (curHead % 16777216) ~= 0
            local strength = 0
            if isPtr and isAligned and low24ok then
                if tailMatch then strength = 3
                else
                    local zeroTail = true
                    for zt = 8, 56, 8 do
                        if mem.rd64n(bufCur + off + zt) ~= 0 then
                            zeroTail = false break
                        end
                    end
                    if zeroTail then strength = 2
                    else
                        local zeroAfter32 = true
                        local za = 32
                        while za < config.CONTROL_SIZE do
                            if mem.rd64n(bufCur + off + za) ~= 0 then
                                zeroAfter32 = false break
                            end
                            za = za + 8
                        end
                        if zeroAfter32 then strength = 1 end
                    end
                end
            end
            if strength > 0 then
                candidates[#candidates + 1] = {
                    offset = off, target = curHead,
                    previous = prevHead, changedLink = tailMatch,
                    zeroTail = strength == 2, strength = strength }
            end
        end
        off = off + config.CONTROL_SIZE
    end
    return { prefixOk = prefixN == primeHex, curEnd = curEnd,
             changed = changed, clCount = clCount, candidates = candidates }
end

function M.releaseNeighborsAndFindPointers(S, st)
    local config = st.config
    local pointerCandidates = {}
    local releaseRounds, monitoringRounds, totalChangedLinks = 0, 0, 0
    local stopReason, readError = nil, nil
    local extraStorages = { unpack(st.extraStorages) }
    if not st.baseline.snapshotOk then
        stopReason = "baseline-not-qualified"
    elseif #extraStorages == 0 then
        stopReason = "no-neighbors"
    end
    local bufPrev, bufCur = st.baseline.previousBuffer, st.baseline.currentBuffer
    local prevEnd, snapshotOk = st.baseline.prevEnd, st.baseline.snapshotOk

    if snapshotOk then
        for ri = 1, #extraStorages do
            if not snapshotOk then break end
            local nb = extraStorages[ri]
            S.close(nb)
            extraStorages[ri] = 0
            mem.fill(bufCur, 0xA5, config.CACHE_READ_SIZE)
            local readN = ipc.ipcStorageRead(S, st.candidateHandle,
                config.ALIAS_OFFSET, config.CACHE_READ_SIZE, bufCur)
            if readN.error ~= 0 then
                stopReason = "snapshot-read-failed"
                readError = readN.error
                break
            end
            local scres = scanSnapshotChanges(bufPrev, bufCur, prevEnd,
                                              config, st.primeHex)
            for _, c in ipairs(scres.candidates) do
                c.round = ri
                c.neighbor = "extra" .. (ri - 1)
                pointerCandidates[#pointerCandidates + 1] = c
            end
            totalChangedLinks = totalChangedLinks + scres.clCount
            releaseRounds = releaseRounds + 1
            bufPrev, bufCur = bufCur, bufPrev
            prevEnd = scres.curEnd
        end
    end

    if snapshotOk and #pointerCandidates == 0 and
       config.MONITORING_ROUNDS > 0 and releaseRounds > 0 then
        for mi = 1, config.MONITORING_ROUNDS do
            if not snapshotOk then break end
            S.sleep(10000000)  -- 10 ms
            mem.fill(bufCur, 0xA5, config.CACHE_READ_SIZE)
            local readM = ipc.ipcStorageRead(S, st.candidateHandle,
                config.ALIAS_OFFSET, config.CACHE_READ_SIZE, bufCur)
            if readM.error ~= 0 then
                stopReason = "monitor-snapshot-read-failed"
                readError = readM.error
                break
            end
            local mscan = scanSnapshotChanges(bufPrev, bufCur, prevEnd,
                                              config, st.primeHex)
            for _, c in ipairs(mscan.candidates) do
                c.round = releaseRounds + mi
                c.neighbor = "monitor" .. (mi - 1)
                pointerCandidates[#pointerCandidates + 1] = c
            end
            totalChangedLinks = totalChangedLinks + mscan.clCount
            monitoringRounds = monitoringRounds + 1
            bufPrev, bufCur = bufCur, bufPrev
            prevEnd = mscan.curEnd
            if #pointerCandidates > 0 then break end
        end
    end

    table.sort(pointerCandidates, function(a, b)
        if b.strength ~= a.strength then return b.strength < a.strength end
        if a.target ~= b.target then return a.target < b.target end
        return a.offset < b.offset
    end)
    return { ok = true, extraStorages = extraStorages,
        pointerCandidates = pointerCandidates, releaseRounds = releaseRounds,
        monitoringRounds = monitoringRounds,
        totalChangedLinks = totalChangedLinks, stopReason = stopReason,
        readError = readError }
end

-- ── S18: address-plan qualification (steps/discovery.mjs:324-705) ─────────

function M.qualifyAddressPlan(S, st)
    local config = st.config
    local addressPlan, addressReadVerified = nil, false
    local metadataPageProbes, rootCandidateScans = 0, 0
    local metadataAnchorChecks = 0
    local rootStageVerified = false
    local verifiedIdentityTargets, domainSession = nil, nil
    local rootCandidateRetryable = false
    local rootPidRead = st.rootPidRead or false
    local addressFailureReason, addressFailureDetail = nil, nil
    local changedLinkCandidates, validAddressPlans = 0, 0
    local addressCopy = st.addressCopy
    local bucketPeriodQualified = nil

    if st.candidateHandle == 0 then
        addressFailureReason = "candidate-storage-unavailable"
    elseif not st.aliasInstalled then
        addressFailureReason = "cache-alias-not-installed"
    elseif not st.pointerCandidates or #st.pointerCandidates == 0 then
        addressFailureReason = "no-pointer-candidates"
    end

    if not addressFailureReason then
        local knownPointers, knownTargetSet = {}, {}
        for _, p in ipairs(st.pointerCandidates) do
            if p.strength == 3 and p.changedLink and
               not knownTargetSet[p.target] then
                knownTargetSet[p.target] = true
                knownPointers[#knownPointers + 1] = p
            end
        end
        table.sort(knownPointers, function(a, b)
            if a.target ~= b.target then return a.target < b.target end
            return a.offset < b.offset
        end)
        changedLinkCandidates = #knownPointers
        if #knownPointers > config.MAX_ADDRESS_CANDIDATES then
            local trimmed = {}
            for i = 1, config.MAX_ADDRESS_CANDIDATES do
                trimmed[i] = knownPointers[i]
            end
            knownPointers = trimmed
        end

        if #knownPointers == 0 then
            addressFailureReason = "no-strength-3-changed-link-target"
        else
            local sizeReply = ipc.ipcStorageGetSize(S, st.candidateHandle)
            if sizeReply.error ~= 0 or sizeReply.size == 0 then
                addressFailureReason = "storage-size-unavailable"
            else
                local allPointerTargets = {}
                for _, p in ipairs(st.pointerCandidates) do
                    allPointerTargets[#allPointerTargets + 1] = p.target
                end
                local candidatePlans = {}
                for _, kp in ipairs(knownPointers) do
                    local okp, plan = pcall(CP.buildLowerWindowPlan,
                        kp.target, sizeReply.size, 0x28000, allPointerTargets)
                    if okp then
                        local enc = ipc.checkAddressHeaderEncoding(S,
                            plan.bytes, st.savedHandle)
                        if enc.ok then
                            candidatePlans[#candidatePlans + 1] = {
                                candidate = kp, plan = plan }
                        end
                    end
                end
                validAddressPlans = #candidatePlans
                if #candidatePlans == 0 then
                    addressFailureReason = "no-valid-address-plans"
                else
                    addressPlan = candidatePlans[1].plan
                    local aliasRecheckBuf = mem.allocPage(0x1000)
                    mem.fill(aliasRecheckBuf, 0xA5, 16)
                    local ar = ipc.ipcStorageRead(S, st.candidateHandle,
                        config.ALIAS_OFFSET, 16, aliasRecheckBuf)
                    local requalified = ar.error == 0 and
                        mem.readHexBytes(aliasRecheckBuf, 16) == st.primeHex
                    if not requalified then
                        addressFailureReason = "alias-recheck-failed"
                        addressPlan = nil
                    else
                        local period = cache.qualifyCacheBucketPeriod(S, {
                            candidateHandle = st.candidateHandle,
                            primeHex = st.primeHex,
                            storageHandle = st.storageHandle,
                            addressCopy = addressCopy,
                            shouldStop = st.shouldStop,
                            -- installAddressHeader inputs:
                            config = config, REQ = st.REQ,
                            candidateCacheNeedsRetirement =
                                addressCopy.candidateCacheNeedsRetirement,
                            copyWavesTotal = addressCopy.copyWavesTotal,
                            dirtyFilePath = st.dirtyFilePath,
                            dirtyWriteBuf = st.dirtyWriteBuf,
                            dirtyWritePkt = st.dirtyWritePkt,
                            gates = st.gates, pinPkt = st.pinPkt,
                            pktBuf = st.pktBuf,
                            rawScheduling = st.rawScheduling,
                            rootSession = st.rootSession,
                            savedHandle = st.savedHandle,
                            sendIndices = st.sendIndices,
                            triggerHandle = st.triggerHandle,
                            waveData = st.waveData, waveExtra = st.waveExtra,
                            wavesJoined = addressCopy.wavesJoined,
                            wavesStarted = addressCopy.wavesStarted,
                            workerResources = st.workerResources,
                            workerStateSafe = addressCopy.workerStateSafe,
                            fragmentBufs = st.fragmentBufs,
                            triggerBuf = st.triggerBuf,
                            analysis = st.analysis })
                        addressCopy = period.addressCopy
                        bucketPeriodQualified = period.ok
                        if not period.ok then
                            addressFailureReason = "cache-bucket-period-unqualified"
                            addressPlan = nil
                        end
                    end

                    local ai = 1
                    while addressPlan and ai <= #candidatePlans do
                        if st.shouldStop and st.shouldStop() then break end
                        local cand = candidatePlans[ai]
                        addressPlan = cand.plan
                        local vr = discovery.verifyAddressCandidate(S,
                            cand.plan, "cand", ai, {
                                config = config, addressPlan = addressPlan,
                                candidateHandle = st.candidateHandle,
                                storageHandle = st.storageHandle,
                                addressCopy = addressCopy,
                                shouldStop = st.shouldStop,
                                REQ = st.REQ,
                                candidateCacheNeedsRetirement =
                                    addressCopy.candidateCacheNeedsRetirement,
                                copyWavesTotal = addressCopy.copyWavesTotal,
                                dirtyFilePath = st.dirtyFilePath,
                                dirtyWriteBuf = st.dirtyWriteBuf,
                                dirtyWritePkt = st.dirtyWritePkt,
                                gates = st.gates, pinPkt = st.pinPkt,
                                pktBuf = st.pktBuf,
                                rawScheduling = st.rawScheduling,
                                rootSession = st.rootSession,
                                savedHandle = st.savedHandle,
                                sendIndices = st.sendIndices,
                                triggerHandle = st.triggerHandle,
                                waveData = st.waveData,
                                waveExtra = st.waveExtra,
                                wavesJoined = addressCopy.wavesJoined,
                                wavesStarted = addressCopy.wavesStarted,
                                workerResources = st.workerResources,
                                workerStateSafe = addressCopy.workerStateSafe,
                                fragmentBufs = st.fragmentBufs,
                                triggerBuf = st.triggerBuf,
                                analysis = st.analysis })
                        addressCopy = vr.addressCopy
                        if vr.verified then
                            addressReadVerified = true
                            local md = discovery.discoverMetadataAnchors(S,
                                addressPlan, "cand", {
                                    config = config, addressPlan = addressPlan,
                                    candidateHandle = st.candidateHandle,
                                    metadataAnchorChecks = metadataAnchorChecks })
                            metadataAnchorChecks = md.metadataAnchorChecks or
                                metadataAnchorChecks
                            if not md.ok then
                                addressFailureReason =
                                    "metadata-anchor-discovery-failed"
                                addressFailureDetail = md.error
                                if md.continueSeed and ai < #candidatePlans then
                                    ai = ai + 1
                                else break end
                            elseif #md.anchors == 0 then
                                addressFailureReason = "no-metadata-anchors"
                                if md.continueSeed and ai < #candidatePlans then
                                    ai = ai + 1
                                else break end
                            else
                                local stopSeedScan = false
                                for mi = 1, #md.anchors do
                                    if rootCandidateScans >=
                                       config.MAX_ROOT_LAYOUT_SCANS or
                                       metadataPageProbes >=
                                       config.MAX_METADATA_PAGE_PROBES then
                                        break
                                    end
                                    local anchor = md.anchors[mi]
                                    metadataPageProbes = metadataPageProbes + 1
                                    local mp = discovery.qualifyMetadataPage(S,
                                        anchor, "page", allPointerTargets, {
                                            config = config,
                                            addressPlan = addressPlan,
                                            metadataPageProbes =
                                                metadataPageProbes,
                                            storageHandle = st.storageHandle,
                                            candidateHandle =
                                                st.candidateHandle,
                                            savedHandle = st.savedHandle,
                                            addressCopy = addressCopy,
                                            shouldStop = st.shouldStop,
                                            REQ = st.REQ,
                                            candidateCacheNeedsRetirement =
                                                addressCopy.candidateCacheNeedsRetirement,
                                            copyWavesTotal =
                                                addressCopy.copyWavesTotal,
                                            dirtyFilePath = st.dirtyFilePath,
                                            dirtyWriteBuf = st.dirtyWriteBuf,
                                            dirtyWritePkt = st.dirtyWritePkt,
                                            gates = st.gates,
                                            pinPkt = st.pinPkt,
                                            pktBuf = st.pktBuf,
                                            rawScheduling =
                                                st.rawScheduling,
                                            rootSession = st.rootSession,
                                            savedHandle2 = st.savedHandle,
                                            sendIndices = st.sendIndices,
                                            triggerHandle =
                                                st.triggerHandle,
                                            waveData = st.waveData,
                                            waveExtra = st.waveExtra,
                                            wavesJoined =
                                                addressCopy.wavesJoined,
                                            wavesStarted =
                                                addressCopy.wavesStarted,
                                            workerResources =
                                                st.workerResources,
                                            workerStateSafe =
                                                addressCopy.workerStateSafe,
                                            fragmentBufs =
                                                st.fragmentBufs,
                                            triggerBuf = st.triggerBuf,
                                            analysis = st.analysis })
                                    addressCopy = mp.addressCopy or addressCopy
                                    if mp.ok then
                                        addressPlan = mp.plan
                                        rootCandidateScans =
                                            rootCandidateScans + 1
                                        local ir = scan.inspectFspIdentityTargetsReadOnly(
                                            S, { config = config,
                                                addressPlan = addressPlan,
                                                candidateHandle =
                                                    st.candidateHandle,
                                                domainSession = domainSession,
                                                rootCandidateRetryable =
                                                    rootCandidateRetryable,
                                                rootPidRead = rootPidRead,
                                                rootSession = st.rootSession,
                                                verifiedIdentityTargets =
                                                    verifiedIdentityTargets })
                                        rootStageVerified = ir.ok
                                        domainSession = ir.domainSession
                                        rootCandidateRetryable =
                                            ir.rootCandidateRetryable
                                        rootPidRead = ir.rootPidRead
                                        verifiedIdentityTargets =
                                            ir.verifiedIdentityTargets
                                        if rootStageVerified then break end
                                        if rootCandidateRetryable then
                                            -- next anchor
                                        else
                                            stopSeedScan = true break
                                        end
                                    elseif not mp.continueScan then
                                        addressFailureReason =
                                            "metadata-page-guard-failed"
                                        addressFailureDetail = mp.error
                                        stopSeedScan = true break
                                    end
                                end
                                if rootStageVerified then break end
                                if stopSeedScan then break end
                                if rootCandidateScans >=
                                   config.MAX_ROOT_LAYOUT_SCANS then break end
                                if metadataPageProbes >=
                                   config.MAX_METADATA_PAGE_PROBES then break end
                                if ai < #candidatePlans then ai = ai + 1
                                else break end
                            end
                        else
                            if not vr.continueScan then
                                addressFailureReason =
                                    "address-candidate-read-or-copy-failed"
                                break
                            end
                            addressFailureReason =
                                "address-read-guards-rejected-candidates"
                            ai = ai + 1
                        end
                    end
                end
            end
        end
    end

    if not addressReadVerified then
        if not addressFailureReason then
            addressFailureReason = "address-read-not-qualified"
        end
    elseif not rootStageVerified then
        addressFailureReason = "root-identity-not-verified"
        if not addressFailureDetail and rootCandidateRetryable then
            addressFailureDetail = "more-candidates-may-qualify"
        end
    else
        addressFailureReason = nil
        addressFailureDetail = nil
    end

    return { ok = true, addressCopy = addressCopy,
        addressPlan = addressPlan,
        addressReadVerified = addressReadVerified,
        changedLinkCandidates = changedLinkCandidates,
        validAddressPlans = validAddressPlans,
        bucketPeriodQualified = bucketPeriodQualified,
        addressFailureReason = addressFailureReason,
        addressFailureDetail = addressFailureDetail,
        metadataPageProbes = metadataPageProbes,
        rootCandidateScans = rootCandidateScans,
        rootPidRead = rootPidRead, rootStageVerified = rootStageVerified,
        domainSession = domainSession,
        verifiedIdentityTargets = verifiedIdentityTargets }
end

-- ── S21-S22: cleanup (cleanup.mjs:178-501) ────────────────────────────────

function M.formatUnsafeState(reason)
    local detail = tostring(reason or "retained endpoint may be active")
    return "STATE IS UNSAFE - " .. detail ..
        ". Do not close the game or reboot normally; hard reboot now " ..
        "(hold Power for 15 seconds)."
end

function M.retireCandidateCacheAndClose(S, st)
    local addressCopy = st.addressCopy
    local function retainedState(active, unsafe, retired)
        local state = {}
        for k, v in pairs(addressCopy or {}) do state[k] = v end
        state.retainedEndpointActive = active
        state.retainedEndpointUnsafe = unsafe
        state.retainedEndpointRetired = retired
        state.workerStateSafe = not unsafe and st.workerStateSafe == true
        return state
    end
    local candidateHandle = st.candidateHandle or 0
    local candidateCacheRetired = false
    local candidateCloseSafe = st.workerStateSafe ~= false
    local workersQuiesced = st.workerStateSafe == true
    local stateSafe = st.workerStateSafe == true
    local retirementFailureReason = nil
    local cache = require("bl.fs_cache")

    if addressCopy and addressCopy.retainedEndpointActive then
        if not candidateCloseSafe or candidateHandle == 0 or
           type(st.retireRetainedEndpoint) ~= "function" then
            return { ok = false,
                addressCopy = retainedState(true, true, false),
                candidateCacheRetired = false, candidateHandle = candidateHandle,
                workerStateSafe = false, workersQuiesced = workersQuiesced,
                failureReason = "retained-endpoint-state-unsafe",
                unsafeMessage = M.formatUnsafeState(
                    "Retained endpoint cannot be retired.") }
        end
        local okr, rr = pcall(st.retireRetainedEndpoint)
        if not okr or not (rr and rr.retired) then
            return { ok = false,
                addressCopy = retainedState(true, true, false),
                candidateCacheRetired = false, candidateHandle = candidateHandle,
                workerStateSafe = false, workersQuiesced = workersQuiesced,
                failureReason = "retained-endpoint-retirement-failed: " ..
                    tostring(rr),
                unsafeMessage = M.formatUnsafeState(
                    "Retained endpoint retirement failed: " .. tostring(rr)) }
        end
        local closeResult = S.close(candidateHandle) % 4294967296
        if closeResult ~= 0 then
            return { ok = false,
                addressCopy = retainedState(true, true, false),
                candidateCacheRetired = false, candidateHandle = candidateHandle,
                workerStateSafe = false, workersQuiesced = workersQuiesced,
                failureReason = "retained-candidate-close-failed",
                unsafeMessage = M.formatUnsafeState(
                    "Retained candidate close failed.") }
        end
        local retiredState = retainedState(false, false, true)
        retiredState.candidateCacheRetired = true
        return { ok = true, addressCopy = retiredState,
            candidateCacheRetired = true, candidateHandle = 0,
            workerStateSafe = stateSafe, workersQuiesced = workersQuiesced }
    end

    -- State A: alias only — invalidate then verify on a fresh handle.
    if candidateHandle ~= 0 and st.candidateCacheNeedsRetirement and
       candidateCloseSafe then
        local storageInvalidated = false
        local size = ipc.ipcStorageGetSize(S, candidateHandle)
        if size.error == 0 and size.size > 0 then
            local inv = ipc.ipcStorageInvalidate(S, candidateHandle, 0, size.size)
            storageInvalidated = inv.error == 0
        end
        if storageInvalidated then
            -- verify: candidate prefix then fresh-handle readback
            local function readStorageHex(handle, offset)
                local buffer = mem.allocPage(0x1000)
                mem.fill(buffer, 0xA5, 16)
                local rd = ipc.ipcStorageRead(S, handle, offset, 16, buffer)
                if rd.error ~= 0 then return nil end
                return mem.readHexBytes(buffer, 16)
            end
            local expectedPrefix = addressCopy and addressCopy.primeHex
            local expectedAlias = addressCopy and addressCopy.aliasControlHex
            local hasBaseline = expectedPrefix and expectedAlias and
                expectedPrefix ~= expectedAlias
            local verification = { stage = "verification-baseline-unavailable" }
            if hasBaseline then
                local cp0 = readStorageHex(candidateHandle, 0)
                if cp0 ~= expectedPrefix then
                    verification = { stage = "candidate-prefix-mismatch" }
                else
                    local cc = S.close(candidateHandle) % 4294967296
                    if cc ~= 0 then
                        verification = { stage = "candidate-close-failed" }
                    else
                        candidateHandle = 0
                        local fresh = ipc.openContentStorage(S, st.rootSession)
                        if fresh == 0 then
                            verification = { stage = "fresh-storage-open-failed" }
                        else
                            local fp = readStorageHex(fresh, 0)
                            local fa = cache.inspectCandidateCacheAlias(S,
                                fresh, addressCopy)
                            local matches = fp == expectedPrefix and
                                fa.state == "original"
                            local fc = S.close(fresh) % 4294967296
                            if fc ~= 0 then
                                verification = { stage =
                                    "fresh-storage-close-failed" }
                            elseif matches then
                                verification = { stage = "ok", ok = true }
                            else
                                verification = { stage =
                                    "fresh-storage-readback-mismatch" }
                            end
                        end
                    end
                end
            end
            if verification.ok then
                candidateCacheRetired = true
            else
                candidateCloseSafe = false
                retirementFailureReason = "candidate-cache-verification-unconfirmed"
            end
        else
            candidateCloseSafe = false
            retirementFailureReason = "candidate-cache-invalidation-unconfirmed"
        end
    end

    if candidateHandle ~= 0 and candidateCloseSafe then
        S.close(candidateHandle)
        candidateHandle = 0
    elseif candidateHandle ~= 0 then
        retirementFailureReason = retirementFailureReason or
            "candidate-close-skipped-unsafe-state"
    end

    return { ok = true,
        addressCopy = { candidateCacheRetired = candidateCacheRetired },
        candidateCacheRetired = candidateCacheRetired,
        candidateHandle = candidateHandle,
        workerStateSafe = stateSafe, workersQuiesced = workersQuiesced,
        failureReason = retirementFailureReason }
end

function M.cleanupScratchAndHandles(S, st)
    local cleanupExpectedHandles = 0
    local function count(h) if h and h ~= 0 then
        cleanupExpectedHandles = cleanupExpectedHandles + 1 end end
    for _, h in ipairs(st.saveClones or {}) do count(h) end
    for _, h in ipairs(st.rootClones or {}) do count(h) end
    count(st.triggerHandle) count(st.extentTriggerHandle)
    count(st.savedHandle) count(st.temporaryHandle) count(st.storageHandle)
    count(st.auxiliaryStorageHandle) count(st.pinHandle)
    for _, h in ipairs(st.extraStorages or {}) do count(h) end
    if st.domainSession and not st.keepDomainSessionOpen then
        count(st.domainSession.handle)
    end
    count(st.rootSession)

    local cleanupAllowed = (st.workerStateSafe ~= false) and
        (st.retainedEndpointActive or not st.candidateCacheNeedsRetirement or
         st.candidateCacheRetired)
    local cleanupAttempted = false
    local cleanupDeleteTransport, cleanupRemoveResult = nil, nil
    local cleanupCommitTransport, cleanupCommitResult = nil, nil
    local cleanupHandlesClosed, cleanupCloseFailures = 0, {}

    if cleanupAllowed then
        cleanupAttempted = true
        if st.dirtyFileSize and st.dirtyFileSize > 0 and st.dirtyFilePath then
            ipc.ipcFileInvalidate(S, st.savedHandle, st.dirtyFilePath,
                                  st.dirtyFileSize)
        end
        local deleteStatus = ipc.ipcDeleteDirectoryRecursivelyChecked(
            S, st.savedHandle, st.SCRATCH_DIR)
        cleanupDeleteTransport = deleteStatus.transport
        cleanupRemoveResult = deleteStatus.result
        local commitStatus = ipc.ipcCommitChecked(S, st.savedHandle)
        cleanupCommitTransport = commitStatus.transport
        cleanupCommitResult = commitStatus.result

        local function closeForCleanup(handle, label)
            if not handle or handle == 0 then return end
            local r = S.close(handle) % 4294967296
            if r ~= 0 then
                cleanupCloseFailures[#cleanupCloseFailures + 1] =
                    label .. "=" .. mem.hex32(r)
            else
                cleanupHandlesClosed = cleanupHandlesClosed + 1
            end
        end
        for i, h in ipairs(st.saveClones or {}) do
            closeForCleanup(h, "save-clone-" .. i) end
        for i, h in ipairs(st.rootClones or {}) do
            closeForCleanup(h, "root-clone-" .. i) end
        closeForCleanup(st.triggerHandle, "trigger")
        closeForCleanup(st.extentTriggerHandle, "extent-trigger")
        closeForCleanup(st.savedHandle, "save-fs")
        closeForCleanup(st.temporaryHandle, "temporary-fs")
        closeForCleanup(st.storageHandle, "storage")
        closeForCleanup(st.auxiliaryStorageHandle, "aux-storage")
        closeForCleanup(st.pinHandle, "pin")
        for i, h in ipairs(st.extraStorages or {}) do
            closeForCleanup(h, "extra-storage-" .. i) end
        if st.domainSession and not st.keepDomainSessionOpen then
            closeForCleanup(st.domainSession.handle, "identity-domain-session")
        end
        closeForCleanup(st.rootSession, "fsp-session")
    end

    local cleanupOk = cleanupAttempted and cleanupDeleteTransport == 0 and
        cleanupRemoveResult == 0 and cleanupCommitTransport == 0 and
        cleanupCommitResult == 0 and
        cleanupHandlesClosed == cleanupExpectedHandles and
        #cleanupCloseFailures == 0
    return { ok = true, cleanupVerified = cleanupOk,
             attempted = cleanupAttempted, skipped = not cleanupAttempted,
             workerStateSafe = st.workerStateSafe ~= false,
             deleteTransport = cleanupDeleteTransport,
             deleteResult = cleanupRemoveResult,
             commitTransport = cleanupCommitTransport,
             commitResult = cleanupCommitResult,
             handlesClosed = cleanupHandlesClosed,
             expectedHandles = cleanupExpectedHandles,
             closeErrors = cleanupCloseFailures }
end

return M
