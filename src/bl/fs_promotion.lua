-- fs_promotion.lua — port of CivSwitchFS src/core/promotion.mjs
-- (runPromotionStep + runPromotionAndUserStorageProbe): retained two-bucket
-- endpoint, PID writes with full-object verification, cmd-110 User proof.
local mem = require("bl.fs_mem")
local ipc = require("bl.fs_ipc")
local planmod = require("bl.fs_plan")
local cache = require("bl.fs_cache")

local AB, CP = planmod.AB, planmod.CP
local M = {}

local function u64Bytes(value)
    local bytes = {}
    AB.writeU64LE(bytes, 0, value)
    return bytes
end

local function zeroBytes(n)
    local bytes = {}
    for i = 1, n do bytes[i] = 0 end
    return bytes
end

-- cacheEntry (promotion.mjs:212-222).
local function cacheEntry(offset, address)
    local bytes = zeroBytes(0x30)
    AB.writeU64LE(bytes, 0, offset)
    AB.writeU64LE(bytes, 8, 0x4000)
    bytes[0x11] = 1 bytes[0x12] = 1 bytes[0x13] = 1
    AB.writeU64LE(bytes, 0x20, address)
    AB.writeU64LE(bytes, 0x28, 0x4000)
    return bytes
end

-- hasOnlySafeCacheTail (promotion.mjs:224-255) — same shape as scan's guard.
local function hasOnlySafeCacheTail(bytes)
    local tail = {}
    for i = 0x31, 0x5A0 do tail[#tail + 1] = bytes[i] or 0 end
    local any = false
    for _, v in ipairs(tail) do if v ~= 0 then any = true break end end
    if not any then return true end
    local startp, exact
    if tail[1] == 0x41 then startp = 0
    elseif tail[1] == 0 and tail[2] == 0x41 then startp = 1
    elseif AB.toHex(tail, 0, 8) == "0000400100000000" then startp = 8 exact = true
    elseif AB.toHex(tail, 0, 5) == "0000400100" then
        startp = (tail[6] == 0) and 6 or 5
    else return false end
    local endp = -1
    for ti = startp + 1, #tail do
        if tail[ti] == 0 then endp = ti - 1 - startp break end
    end
    if endp <= 0 or (exact and endp ~= 552) then return false end
    local slash = false
    for pi = 0, endp - 1 do
        local v = tail[startp + 1 + pi]
        if v ~= 0x41 and v ~= 0x2F then return false end
        if v == 0x2F then slash = true end
    end
    if not slash then return false end
    for zi = startp + endp + 1, #tail do
        if tail[zi] ~= 0 then return false end
    end
    return true
end

function M.runPromotionStep(S, input)
    local addressCopy = input.addressCopy
    local promotionAttempted = false
    local promotionOutcome = nil
    local workerStateSafe = input.workerStateSafe
    if input.addressReadVerified and input.rootStageVerified and
       input.verifiedIdentityTargets and input.domainSession and
       input.candidateHandle ~= 0 and input.addressPlan then
        promotionAttempted = true
        local ok, outcome = pcall(M.runProbe, S, input)
        if not ok then
            outcome = { promoted = false, error = tostring(outcome) }
        end
        promotionOutcome = outcome
        addressCopy = outcome.addressCopy or addressCopy
        if addressCopy and addressCopy.workerStateSafe == false then
            workerStateSafe = false
        end
        if not outcome.restored and not outcome.promotionRetained and
           not outcome.promoted then
            workerStateSafe = false
        end
    end
    return { promotionAttempted = promotionAttempted,
             promotionOutcome = promotionOutcome,
             restored = promotionOutcome and promotionOutcome.restored or false,
             promotionRetained = promotionOutcome and
                 promotionOutcome.promotionRetained or false,
             addressCopy = addressCopy, workerStateSafe = workerStateSafe,
             retireRetainedEndpoint = promotionOutcome and
                 promotionOutcome.retireRetainedEndpoint or nil }
end

-- Restore only fields that still match the exact promoted snapshot. Never
-- write an unknown object; re-read the entire object before and after each
-- PID write and verify every original snapshot once more at the end.
function M.restorePidSnapshots(fields, readObject, writePid)
    local restoreOk, details, states = true, {}, {}
    for i, field in ipairs(fields) do
        local didRead, current = pcall(readObject, field,
            "retained restore check")
        if not didRead then
            states[i] = "unreadable"
            restoreOk = false
            details[#details + 1] = field.name .. ": retained-read-failed"
        elseif AB.equal(current, field.beforeBytes) then
            states[i] = "original"
        elseif field.expectedPromotedBytes and
               AB.equal(current, field.expectedPromotedBytes) then
            states[i] = "promoted"
        else
            states[i] = "unknown"
            restoreOk = false
            details[#details + 1] =
                field.name .. ": changed-from-both-snapshots"
        end
    end
    for i = #fields, 1, -1 do
        local field = fields[i]
        if states[i] == "promoted" then
            local didRestore, restoreErr = pcall(function()
                local current = readObject(field,
                    "retained restore target check")
                if not AB.equal(current, field.expectedPromotedBytes) then
                    error("changed-before-restore-write")
                end
                writePid(field)
                local after = readObject(field,
                    "retained restore readback")
                if not AB.equal(after, field.beforeBytes) then
                    error("exact-object-readback-failed")
                end
            end)
            if not didRestore then
                restoreOk = false
                details[#details + 1] = field.name .. ": restore-failed: " ..
                    tostring(restoreErr)
            end
        end
    end
    for _, field in ipairs(fields) do
        local didRead, current = pcall(readObject, field,
            "final retained restore verification")
        if not didRead or not AB.equal(current, field.beforeBytes) then
            restoreOk = false
            details[#details + 1] =
                field.name .. ": final-object-verification-failed"
        end
    end
    return restoreOk, details
end

function M.runProbe(S, input)
    local config = input.config
    local addressPlan = input.addressPlan
    local domainSession = input.domainSession
    local candidateHandle = input.candidateHandle
    local verified = input.verifiedIdentityTargets
    local fields = verified.fields
    local readBuf = mem.allocPage(config.ROOT_CAPTURE_CHUNK + 0x2000)
    local writeBuf = mem.allocPage(0x1000)
    local contentFsHandle = 0
    local contentFsObjectIds = {}
    local retainedEndpoint = nil
    local retainedEndpointReady = false
    local retainedSetupStarted = false
    local activePlan = addressPlan
    local outcome = { promoted = false, openedUserFs = false,
        listedUserRoot = false, restored = false, listCount = 0,
        promotionRetained = false, contentFsHandleClosed = true,
        contentFsDomainObjectClosed = true,
        addressCopy = input.addressCopy }

    local function fail(msg)
        outcome.error = msg
        error(msg)
    end

    local function readObject(field, stage)
        if retainedEndpointReady then
            return M.retainedReadMemory(S, retainedEndpoint, field.object,
                                        field.objectSize, stage, candidateHandle,
                                        addressPlan)
        end
        local reply = cache.readFsAddressBytes(S, {
            config = config, addressPlan = activePlan,
            candidateHandle = candidateHandle,
            address = field.object, length = field.objectSize,
            outputBuf = readBuf })
        if not reply.ok then fail(stage .. " " .. field.name .. " read failed") end
        return reply.bytes
    end

    local function logicalRead(offset, length, stage)
        if offset < 0 or length <= 0 or length > 0x4000 or
           offset + length > addressPlan.storageSize then
            fail(stage .. " logical read is outside IStorage")
        end
        mem.fill(readBuf, 0xA5, length)
        local reply = ipc.ipcStorageRead(S, candidateHandle, offset, length,
                                         readBuf)
        if reply.error ~= 0 or reply.transport ~= 0 then
            fail(stage .. " IStorage::Read transport=" ..
                 mem.hex32(reply.transport or 0) .. " result=" ..
                 mem.hex32(reply.error))
        end
        local bytes = {}
        for i = 0, length - 1 do bytes[i + 1] = mem.rd8(readBuf + i) end
        return bytes
    end

    local function logicalWrite(offset, bytes, stage)
        if offset < 0 or #bytes == 0 or #bytes > 0x4000 or
           offset + #bytes > addressPlan.storageSize then
            fail(stage .. " logical write is outside IStorage")
        end
        local allZero = true
        for _, b in ipairs(bytes) do if b ~= 0 then allZero = false break end end
        if allZero then mem.fill(writeBuf, 0, #bytes)
        else
            for i = 1, #bytes do mem.wr8(writeBuf + i - 1, bytes[i]) end
        end
        local reply = ipc.ipcStorageWrite(S, candidateHandle, offset, writeBuf,
                                          #bytes)
        if reply.transport ~= 0 or reply.error ~= 0 then
            fail(stage .. " IStorage::Write transport=" ..
                 mem.hex32(reply.transport or 0) .. " result=" ..
                 mem.hex32(reply.error))
        end
    end

    local function calculateWriteOffset(address, stage)
        local startAddr = activePlan.lowerWindow.proposedStart
        local endAddr = activePlan.target + config.CONTROL_SIZE
        if address < startAddr or address + 8 > endAddr then
            fail(stage .. " is outside the qualified address window")
        end
        local offset = address - activePlan.addressBias
        if offset < 0 or offset + 8 > activePlan.storageSize or
           activePlan.addressBias + offset ~= address then
            fail(stage .. " write offset is outside IStorage")
        end
        local cycle = activePlan.cycle or config.ROOT_CAPTURE_CHUNK
        local alignedBlock = math.floor(offset / config.CONTROL_SIZE) *
                             config.CONTROL_SIZE
        if cycle <= 0 or alignedBlock % cycle ~= 0 then
            fail(stage .. " write offset is not in a qualified cache bucket")
        end
        return offset
    end

    local function bootstrapWrite(address, bytes, stage)
        local offset = address - activePlan.addressBias
        local within = offset % config.CONTROL_SIZE
        if within + #bytes > config.CONTROL_SIZE or
           address < activePlan.lowerWindow.proposedStart or
           address + #bytes > activePlan.target + config.CONTROL_SIZE then
            fail(stage .. " is outside the retained bootstrap block")
        end
        local writeAt = calculateWriteOffset(address, stage)
        logicalWrite(writeAt, bytes, stage)
        local observed = cache.readFsAddressBytes(S, {
            config = config, addressPlan = activePlan,
            candidateHandle = candidateHandle, address = address,
            length = #bytes, outputBuf = readBuf })
        if not observed.ok or not AB.equal(observed.bytes, bytes) then
            fail(stage .. " readback differs")
        end
    end

    local function installPlan(plan, stage)
        if activePlan == plan then return end
        activePlan = nil
        local installed = cache.installAddressHeader(S, {
            config = config, REQ = input.REQ,
            G = input.addressCopy.G,
            addressCopy = input.addressCopy,
            candidateHandle = candidateHandle,
            candidateCacheNeedsRetirement = input.addressCopy.candidateCacheNeedsRetirement,
            copyWavesTotal = input.addressCopy.copyWavesTotal,
            dirtyFilePath = input.addressCopy.dirtyFilePath,
            dirtyWriteBuf = input.addressCopy.dirtyWriteBuf,
            dirtyWritePkt = input.addressCopy.dirtyWritePkt,
            gates = input.addressCopy.gates, pinPkt = input.addressCopy.pinPkt,
            pktBuf = input.addressCopy.pktBuf,
            rawScheduling = input.addressCopy.rawScheduling,
            rootSession = input.addressCopy.rootSession,
            savedHandle = input.addressCopy.savedHandle,
            sendIndices = input.addressCopy.sendIndices,
            triggerHandle = input.addressCopy.triggerHandle,
            waveData = input.addressCopy.waveData,
            waveExtra = input.addressCopy.waveExtra,
            wavesJoined = input.addressCopy.wavesJoined,
            wavesStarted = input.addressCopy.wavesStarted,
            workerResources = input.addressCopy.workerResources,
            workerStateSafe = input.addressCopy.workerStateSafe,
            fragmentBufs = input.addressCopy.fragmentBufs,
            triggerBuf = input.addressCopy.triggerBuf,
            analysis = input.addressCopy.analysis,
            shouldStop = nil,
            desiredBytes = plan.bytes, stageName = stage })
        input.addressCopy = installed.addressCopy or input.addressCopy
        outcome.addressCopy = input.addressCopy
        if not installed.ok then
            fail(stage .. " cache-header copy was not qualified")
        end
        activePlan = plan
    end

    local ok, err = pcall(function()
        -- Phase 1: freshness validation.
        for i, field in ipairs(fields) do
            if #field.beforeBytes ~= field.objectSize or
               not planmod.RL.isCanonicalPointer(field.object) or
               field.pidOffset + 8 > field.objectSize or
               AB.readU64LEn(field.beforeBytes, field.pidOffset) ~= field.before then
                fail(field.name .. " stored identity snapshot is inconsistent")
            end
            for prior = 1, i - 1 do
                local p = fields[prior]
                if field.object < p.object + p.objectSize and
                   p.object < field.object + field.objectSize then
                    fail(field.name .. " overlaps the " .. p.name)
                end
            end
            local current = readObject(field, "pre-write")
            if not AB.equal(current, field.beforeBytes) then
                fail(field.name .. " object changed since the original verification")
            end
            field.expectedPromotedBytes = { unpack(field.beforeBytes) }
            AB.writeU64LE(field.expectedPromotedBytes, field.pidOffset, 1)
        end

        -- Phase 2: retained endpoint installation (promotion.mjs:413-558).
        local layout = verified.retainedCache
        if not layout then fail("no unique qualified retained cache array/owner pair") end
        local array, owner = layout.array, layout.owner
        if array < 0x100000000 or array >= 0x8000000000 or array % 8 ~= 0 or
           AB.readU64LEn(layout.ownerBytes, 0x20) ~= addressPlan.storageSize or
           AB.readU64LEn(layout.ownerBytes, 0x28) ~= 0x4000 or
           AB.readU64LEn(layout.ownerBytes, 0x48) ~= array or
           AB.readU64LEn(layout.ownerBytes, 0x50) ~= 0x5A0 or
           AB.readU32LE(layout.ownerBytes, 0x58) ~= 10 or
           AB.readU64LEn(layout.ownerBytes, 0x60) ~= 14 then
            fail("retained owner snapshot failed structural checks")
        end

        local observedBlock = math.floor(array / config.CONTROL_SIZE) *
                              config.CONTROL_SIZE
        local arrayPlan = CP.buildLowerWindowPlan(array,
            addressPlan.storageSize, addressPlan.cycle or 0x28000,
            { observedBlock })
        retainedSetupStarted = true
        installPlan(arrayPlan, "cache-retained-array")
        local before = cache.readFsAddressBytes(S, {
            config = config, addressPlan = arrayPlan,
            candidateHandle = candidateHandle, address = array,
            length = 0x5A0, outputBuf = readBuf })
        if not before.ok then fail("retained cache array snapshot read failed") end
        local b0, b1 = AB.readU64LE(arrayPlan.bytes, 0)
        local r0a, r0b = AB.readU64LE(before.bytes, 0)
        local r1a, r1b = AB.readU64LE(before.bytes, 8)
        if not (mem.u64eq(r0a, r0b, b0, b1) and mem.u64eq(r1a, r1b,
                AB.readU64LE(arrayPlan.bytes, 8))) or
           before.bytes[0x11] ~= 0 or
           AB.readU64LEn(before.bytes, 0x18) ~= 0 or
           AB.readU64LEn(before.bytes, 0x20) ~= 0 or
           AB.readU64LEn(before.bytes, 0x28) ~= 0 or
           not hasOnlySafeCacheTail(before.bytes) then
            fail("retained bootstrap does not expose its recognized owned cache array")
        end

        local dataOffset, dataEntryOffset = 0x4000, 0x90
        local scratchOffset = 0x5A0 - 0x18
        local scratchAddress = array + scratchOffset
        local originalScratch = {}
        for i = 1, 16 do originalScratch[i] = before.bytes[scratchOffset + i] end
        local anyTail = false
        for i = 0x31, 0x5A0 do
            if before.bytes[i] and before.bytes[i] ~= 0 then anyTail = true break end
        end
        if anyTail then
            bootstrapWrite(array + 0x30, zeroBytes(0x5A0 - 0x30),
                           "retained clear unused cache entries")
        end

        local marker = { 0x52, 0x45, 0x54, 0x41, 0x49, 0x4E, 0x45, 0x44,
                         0x00, 0xFF, 0x11, 0x22, 0xAA, 0x55, 0x99, 0x66 }
        local secondMarker = { 0x52, 0x45, 0x54, 0x41, 0x49, 0x4E, 0x45, 0x44,
                               0x01, 0xEE, 0x22, 0x33, 0xBB, 0x66, 0xAA, 0x77 }
        bootstrapWrite(scratchAddress, marker, "retained scratch marker")
        bootstrapWrite(array + dataEntryOffset, cacheEntry(dataOffset, scratchAddress),
                       "retained data descriptor")
        if not AB.equal(logicalRead(dataOffset, 16, "retained data channel proof"),
                        marker) then
            fail("retained data descriptor did not read its scratch marker")
        end
        logicalWrite(dataOffset, secondMarker, "retained scratch data-channel write")
        local cross = cache.readFsAddressBytes(S, {
            config = config, addressPlan = arrayPlan,
            candidateHandle = candidateHandle, address = scratchAddress,
            length = 16, outputBuf = readBuf })
        if not cross.ok or not AB.equal(cross.bytes, secondMarker) then
            fail("retained data channel did not update the owned scratch marker")
        end
        logicalWrite(dataOffset, originalScratch, "retained scratch restoration")

        bootstrapWrite(array + dataEntryOffset + 0x20, u64Bytes(array),
                       "retained control descriptor retarget")
        local releasedControl = logicalRead(dataOffset, 0x30,
            "retained control channel proof")
        local c0a, c0b = AB.readU64LE(releasedControl, 0)
        local p0a, p0b = AB.readU64LE(arrayPlan.bytes, 0)
        if not mem.u64eq(c0a, c0b, p0a, p0b) then
            fail("retained data channel did not reach its control descriptor")
        end
        local canonicalDataHeader = cacheEntry(dataOffset, array)
        logicalWrite(dataOffset, cacheEntry(0, array),
                     "retained canonical control descriptor")
        local controlArray = logicalRead(0, 0x5A0,
                                         "retained canonical control readback")
        if AB.readU64LEn(controlArray, 0) ~= 0 or
           AB.readU64LEn(controlArray, 8) ~= 0x4000 or
           controlArray[0x11] ~= 0 then
            fail("retained two-bucket descriptors are not canonical")
        end
        for i = 1, 0x30 do
            if controlArray[dataEntryOffset + i] ~= canonicalDataHeader[i] then
                fail("retained two-bucket descriptors are not canonical")
            end
        end

        retainedEndpoint = { array = array, owner = owner,
                             arrayLength = 0x5A0, dataOffset = dataOffset,
                             dataEntryOffset = dataEntryOffset,
                             scratchOffset = scratchOffset, pointer = array,
                             ownerBefore = { unpack(layout.ownerBytes) },
                             ready = false, canonical = true }

        -- Disable the owner's cache loop: iteration count 10 -> 0.
        installPlan(arrayPlan, "cache-retained-array-owner")
        M.setRetainedPointer(S, retainedEndpoint, owner, candidateHandle)
        local ownerBeforeBytes = logicalRead(dataOffset, 0x78,
                                             "retained owner precondition")
        if AB.readU64LEn(ownerBeforeBytes, 0x20) ~= addressPlan.storageSize or
           AB.readU64LEn(ownerBeforeBytes, 0x28) ~= 0x4000 or
           AB.readU64LEn(ownerBeforeBytes, 0x48) ~= array or
           AB.readU64LEn(ownerBeforeBytes, 0x50) ~= 0x5A0 or
           AB.readU32LE(ownerBeforeBytes, 0x58) ~= 10 or
           AB.readU64LEn(ownerBeforeBytes, 0x60) ~= 14 then
            fail("retained owner changed before cache-loop disable")
        end
        logicalWrite(dataOffset + 0x58, { 0, 0, 0, 0 },
                     "retained cache-loop disable")
        local ownerAfterBytes = logicalRead(dataOffset, 0x78,
                                            "retained owner zero-count readback")
        if AB.readU64LEn(ownerAfterBytes, 0x48) ~= array or
           AB.readU32LE(ownerAfterBytes, 0x58) ~= 0 then
            fail("retained cache-loop count did not read back as zero")
        end

        -- Post-disable scratch proof.
        M.setRetainedPointer(S, retainedEndpoint, scratchAddress, candidateHandle)
        if not AB.equal(logicalRead(dataOffset, 16,
                "retained post-disable scratch read"), originalScratch) then
            fail("retained scratch changed after cache-loop disable")
        end
        logicalWrite(dataOffset, marker, "retained post-disable scratch write")
        if not AB.equal(logicalRead(scratchOffset, 16, "ctl"),
                        marker) then
            fail("retained control channel missed the post-disable scratch write")
        end
        logicalWrite(dataOffset, originalScratch,
                     "retained post-disable scratch restore")
        if not AB.equal(logicalRead(scratchOffset, 16,
                "retained scratch restoration readback"), originalScratch) then
            fail("retained scratch restoration after disable differs")
        end
        retainedEndpoint.ready = true
        retainedEndpointReady = true
        outcome.addressCopy.retainedEndpointActive = true

        -- Phase 3+4: PID writes with exact whole-object verification.
        for _, target in ipairs(fields) do
            if target.before ~= 1 then
                local pidAddress = target.object + target.pidOffset
                local immediatelyBefore = readObject(target,
                    "before " .. target.name .. " write")
                if not AB.equal(immediatelyBefore, target.beforeBytes) then
                    fail(target.name .. " changed before its PID write")
                end
                M.retainedWriteMemory(S, retainedEndpoint, pidAddress,
                    u64Bytes(1), "retained PID write " .. target.name,
                    candidateHandle, addressPlan)
                local after = readObject(target, "after " .. target.name .. " write")
                if not AB.equal(after, target.expectedPromotedBytes) then
                    fail(target.name .. " write did not produce the exact expected object")
                end
            end
        end
        for _, f in ipairs(fields) do
            local promotedRead = readObject(f, "promoted verification")
            if not AB.equal(promotedRead, f.expectedPromotedBytes) or
               AB.readU64LEn(promotedRead, f.pidOffset) ~= 1 then
                fail(f.name .. " PID=1 full-object verification failed")
            end
        end
        outcome.promoted = true

        -- Phase 5: cmd 110 User open + / listing.
        local openPacket = mem.allocPage(0x2000)
        local openReply = ipc.sendDomainCmd(S, domainSession.handle,
            domainSession.rootObj, 110, openPacket,
            function() mem.wr32(openPacket + 0x30, 1) end, 4)
        outcome.openTransport = openReply.transport
        outcome.openResult = openReply.result
        outcome.openObjects = openReply.objCount
        if not openReply.ok or openReply.transport ~= 0 or
           openReply.result ~= 0 or openReply.objCount ~= 1 then
            fail("final User content-storage open failed")
        end
        local fsObjects = ipc.readDomainObjects(openPacket, openReply.objCount, 0)
        contentFsObjectIds = fsObjects
        if #fsObjects ~= 1 or fsObjects[1] == 0 then
            fail("OpenContentStorageFileSystem returned no IFileSystem object")
        end
        outcome.openedUserFs = true
        contentFsHandle = ipc.cloneObject(S, domainSession.handle, fsObjects[1])
        if contentFsHandle == 0 then
            fail("could not clone the returned User content filesystem")
        end
        local listing = ipc.ipcListDirectory(S, contentFsHandle, "/", 3)
        outcome.listCount = #listing.entries
        outcome.listedUserRoot = listing.error == 0
        outcome.listTransport = listing.readTransport
        outcome.listResult = listing.error
        if listing.error ~= 0 then
            fail("User content-storage root listing failed")
        end
        outcome.userStorageTestPassed = true
        -- Exposed handoff (the Lua analog of globalThis.fspSrv /
        -- globalThis.fsKaihen, promotion.mjs:723-754):
        outcome.fspSrv = { handle = domainSession.handle,
                           rootObj = domainSession.rootObj }
        outcome.fsKaihen = {
            domainSession = { handle = domainSession.handle,
                              rootObj = domainSession.rootObj },
            candidateHandle = candidateHandle,
            storageSize = addressPlan.storageSize,
            endpoint = retainedEndpoint and {
                array = retainedEndpoint.array, owner = retainedEndpoint.owner,
                arrayLength = retainedEndpoint.arrayLength,
                dataOffset = retainedEndpoint.dataOffset,
                dataEntryOffset = retainedEndpoint.dataEntryOffset,
                scratchOffset = retainedEndpoint.scratchOffset } or nil,
            domainLayout = verified.domainLayout,
            identityObjects = (function()
                local t = {}
                for _, f in ipairs(fields) do
                    t[#t + 1] = { name = f.name, object = f.object,
                                  objectSize = f.objectSize,
                                  pidOffset = f.pidOffset, pid = f.before }
                end
                return t
            end)() }
        outcome.promotionRetained = true
    end)

    if not ok then outcome.error = tostring(err) end
    if contentFsHandle ~= 0 then
        local didClose, fsClose = pcall(S.close, contentFsHandle)
        outcome.fsCloseResult = didClose and fsClose % 4294967296 or nil
        outcome.contentFsHandleClosed = didClose and fsClose % 4294967296 == 0
    end
    outcome.contentFsObjectCloseResults = {}
    for _, objectId in ipairs(contentFsObjectIds) do
        local didClose, objectClose = pcall(ipc.closeDomainObject, S,
            domainSession.handle, objectId)
        local result = didClose and objectClose or tostring(objectClose)
        outcome.contentFsObjectCloseResults[#outcome.contentFsObjectCloseResults + 1] =
            result
        if not didClose or objectClose ~= 0 then
            outcome.contentFsDomainObjectClosed = false
        end
    end

    if outcome.promotionRetained then
        outcome.restored = false
        outcome.retainedEndpointActive = retainedEndpointReady
        outcome.restoreFailureDetails = {}
    elseif outcome.promoted then
        -- The identity fields were fully promoted, but the final User proof
        -- failed. Keep that fact explicit; retirement verifies before close.
        outcome.restored = false
        outcome.pidsRemainPromoted = true
        outcome.retainedEndpointActive = retainedEndpointReady
        outcome.restoreFailureDetails = {}
    else
        local restoreOk, details = true, {}
        if retainedEndpointReady then
            restoreOk, details = M.restorePidSnapshots(fields, readObject,
                function(field)
                    M.retainedWriteMemory(S, retainedEndpoint,
                        field.object + field.pidOffset,
                        u64Bytes(field.before),
                        "retained PID restoration " .. field.name,
                        candidateHandle, addressPlan)
                end)
            outcome.addressCopy.retainedEndpointActive = true
        elseif retainedSetupStarted then
            -- A partially built endpoint is not an ordinary cache alias.
            -- Do not invalidate or close it on an unverified path.
            restoreOk = false
            details[#details + 1] = "retained-endpoint-setup-partial"
            outcome.addressCopy.workerStateSafe = false
            outcome.addressCopy.retainedEndpointUnsafe = true
        else
            for _, field in ipairs(fields) do
                local didRead, current = pcall(readObject, field,
                    "no-write failure inspection")
                if not didRead or not AB.equal(current, field.beforeBytes) then
                    restoreOk = false
                    details[#details + 1] =
                        field.name .. ": original-object-inspection-failed"
                end
            end
        end
        outcome.restored = restoreOk
        outcome.restoreFailureDetails = details
        outcome.retainedEndpointActive = retainedEndpointReady
        if not restoreOk then
            outcome.addressCopy.workerStateSafe = false
            outcome.addressCopy.retainedEndpointUnsafe = true
        end
    end
    -- retireRetainedEndpoint closure for the cleanup state machine.
    local function retireRetainedEndpoint()
        if not retainedEndpointReady or not retainedEndpoint or
           not retainedEndpoint.canonical or retainedEndpoint.retired or
           (not outcome.restored and not outcome.promoted) then
            error("retained endpoint is not in a verified state")
        end
        if not outcome.restored then
            for _, field in ipairs(fields) do
                local current = readObject(field,
                    "retained endpoint pre-retirement identity check")
                if not field.expectedPromotedBytes or
                   not AB.equal(current, field.expectedPromotedBytes) then
                    error(field.name .. " changed before endpoint retirement")
                end
            end
        end
        M.setRetainedPointer(S, retainedEndpoint, retainedEndpoint.owner,
                             candidateHandle)
        local owner = logicalRead(retainedEndpoint.dataOffset, 0x78,
            "retained owner retirement check")
        if AB.readU64LEn(owner, 0x20) ~= addressPlan.storageSize or
           AB.readU64LEn(owner, 0x28) ~= 0x4000 or
           AB.readU64LEn(owner, 0x48) ~= retainedEndpoint.array or
           AB.readU64LEn(owner, 0x50) ~= 0x5A0 or
           AB.readU32LE(owner, 0x58) ~= 0 or
           AB.readU64LEn(owner, 0x60) ~= 14 then
            error("retained owner no longer has the verified zero-count layout")
        end
        retainedEndpoint.ready = false
        retainedEndpoint.retired = true
        outcome.addressCopy.retainedEndpointRetired = true
        return { retired = true, addressCopy = outcome.addressCopy }
    end
    if retainedEndpointReady and
       (outcome.restored or (outcome.promoted and not outcome.promotionRetained)) then
        outcome.retireRetainedEndpoint = retireRetainedEndpoint
    end
    return outcome
end

-- setRetainedPointer (promotion.mjs:325-344): retarget the data-entry
-- descriptor's pointer field through the CONTROL channel — plain IStorage
-- writes at storage offsets [0, 0x5A0) (the control bucket maps the array).
function M.setRetainedPointer(S, state, address, candidateHandle)
    if state.pointer ~= address then
        local entryBytes = u64Bytes(address)
        local writeBuf = mem.allocPage(0x1000)
        for i = 1, 8 do mem.wr8(writeBuf + i - 1, entryBytes[i]) end
        local reply = ipc.ipcStorageWrite(S, candidateHandle,
            state.dataEntryOffset + 0x20, writeBuf, 8)
        if reply.error ~= 0 then
            error("retained pointer write failed: " .. mem.hex32(reply.error))
        end
        local rb = mem.allocPage(0x1000)
        mem.fill(rb, 0xA5, 8)
        local rr = ipc.ipcStorageRead(S, candidateHandle,
            state.dataEntryOffset + 0x20, 8, rb)
        if rr.error ~= 0 or mem.readHexBytes(rb, 8) ~=
           mem.readHexBytes(writeBuf, 8) then
            error("retained pointer readback differs")
        end
        state.pointer = address
    end
end

function M.retainedReadMemory(S, state, address, length, stage,
                              candidateHandle, addressPlan)
    if address < 0x100000000 or address + length >= 0x8000000000 or
       length <= 0 or length > 0x600000 then
        error(stage .. " invalid retained-memory range")
    end
    local parts = {}
    local at = 0
    while at < length do
        M.setRetainedPointer(S, state, address + at, candidateHandle)
        local n = math.min(0x4000, length - at)
        -- logicalRead via direct IPC:
        local readBuf = mem.allocPage(0x4000 + 0x2000)
        mem.fill(readBuf, 0xA5, n)
        local reply = ipc.ipcStorageRead(S, candidateHandle, state.dataOffset,
                                         n, readBuf)
        if reply.error ~= 0 then
            error(stage .. " retained read failed: " .. mem.hex32(reply.error))
        end
        local part = {}
        for i = 0, n - 1 do part[i + 1] = mem.rd8(readBuf + i) end
        parts[#parts + 1] = part
        at = at + n
    end
    local result = {}
    for _, p in ipairs(parts) do
        for _, b in ipairs(p) do result[#result + 1] = b end
    end
    return result
end

function M.retainedWriteMemory(S, state, address, bytes, stage,
                               candidateHandle, addressPlan)
    if #bytes == 0 or #bytes > 0x600000 or
       address < 0x100000000 or address + #bytes >= 0x8000000000 then
        error(stage .. " invalid retained-memory write range")
    end
    local at = 1
    while at <= #bytes do
        local part = {}
        for i = at, math.min(at + 0x4000 - 1, #bytes) do
            part[#part + 1] = bytes[i]
        end
        M.setRetainedPointer(S, state, address + at - 1, candidateHandle)
        local writeBuf = mem.allocPage(0x4000 + 0x1000)
        for i = 1, #part do mem.wr8(writeBuf + i - 1, part[i]) end
        local reply = ipc.ipcStorageWrite(S, candidateHandle, state.dataOffset,
                                          writeBuf, #part)
        if reply.error ~= 0 then
            error(stage .. " retained write failed: " .. mem.hex32(reply.error))
        end
        -- readback
        local check = M.retainedReadMemory(S, state, address + at - 1, #part,
            stage .. " readback", candidateHandle, addressPlan)
        if not AB.equal(check, part) then
            error(stage .. " retained write readback differs")
        end
        at = at + #part
    end
end

return M
