-- fs_scan.lua — port of CivSwitchFS src/core/helpers/scan.mjs
-- (inspectFspIdentityTargetsReadOnly + the chunk scanners).
-- The root object, its NCA/save backends, the domain table and the retained
-- cache array/owner are located and verified READ-ONLY through the alias.
local mem = require("bl.fs_mem")
local ipc = require("bl.fs_ipc")
local planmod = require("bl.fs_plan")
local cache = require("bl.fs_cache")

local AB, RL = planmod.AB, planmod.RL
local M = {}
local STOP = {} -- exact sentinel; Lua error strings add source-location text

function M.closeChallengeClones(S, handles)
    local unclosed = {}
    for i = #handles, 1, -1 do
        local didClose, rc = pcall(S.close, handles[i])
        if not didClose or rc % 4294967296 ~= 0 then
            unclosed[#unclosed + 1] = handles[i]
        end
    end
    return unclosed
end

-- unusedCacheTail (scan.mjs:45-76).
local function unusedCacheTail(bytes, start)
    -- `start` is a zero-based JS byte offset; Lua arrays start at one.
    if #bytes < start + 0x570 then return false end
    local tail = {}
    for i = 1, 0x570 do tail[i] = bytes[start + i] end
    local any = false
    for i = 1, #tail do if tail[i] ~= 0 then any = true break end end
    if not any then return true end
    local pathStart, exactEightBytePath
    if tail[1] == 0x41 then pathStart = 0
    elseif tail[1] == 0 and tail[2] == 0x41 then pathStart = 1
    elseif AB.toHex(tail, 0, 8) == "0000400100000000" then
        pathStart = 8 exactEightBytePath = true
    elseif AB.toHex(tail, 0, 5) == "0000400100" then
        pathStart = (tail[6] == 0) and 6 or 5
    else return false end
    local endp = -1
    for ti = pathStart + 1, #tail do
        if tail[ti] == 0 then endp = ti - 1 - pathStart break end
    end
    if endp <= 0 or (exactEightBytePath and endp ~= 552) then return false end
    local hasSlash = false
    for pi = 0, endp - 1 do
        local v = tail[pathStart + 1 + pi]
        if v ~= 0x41 and v ~= 0x2F then return false end
        if v == 0x2F then hasSlash = true end
    end
    if not hasSlash then return false end
    for zi = pathStart + endp + 1, #tail do
        if tail[zi] ~= 0 then return false end
    end
    return true
end
M.unusedCacheTail = unusedCacheTail

-- inspectFspIdentityTargetsReadOnly (scan.mjs:22-597).
function M.inspectFspIdentityTargetsReadOnly(S, input)
    local config = input.config
    local addressPlan = input.addressPlan
    local candidateHandle = input.candidateHandle
    local rootSession = input.rootSession
    local report = input.reportProgress

    local retainedCacheLayout = nil
    local retainedArrays, retainedOwners = {}, {}
    local arraySeen, ownerSeen = {}, {}
    local retainedHeader0 = { AB.readU64LE(addressPlan.bytes, 0) }
    local retainedHeader1 = { AB.readU64LE(addressPlan.bytes, 8) }

    local function rememberRetainedArray(address, bytes, offset)
        if offset < 0 or offset + 0x5A0 > #bytes then return end
        local h0a, h0b = AB.readU64LE(bytes, offset)
        local h1a, h1b = AB.readU64LE(bytes, offset + 8)
        if h0a ~= retainedHeader0[1] or h0b ~= retainedHeader0[2] or
           h1a ~= retainedHeader1[1] or h1b ~= retainedHeader1[2] or
           bytes[offset + 0x11] ~= 0 or
           AB.readU64LEn(bytes, offset + 0x18) ~= 0 or
           AB.readU64LEn(bytes, offset + 0x20) ~= 0 or
           AB.readU64LEn(bytes, offset + 0x28) ~= 0 or
           not unusedCacheTail(bytes, offset + 0x30) then return end
        local key = ("%x"):format(address)
        if arraySeen[key] then return end
        arraySeen[key] = true
        local slice = {}
        for i = 1, 0x5A0 do slice[i] = bytes[offset + i] or 0 end
        retainedArrays[#retainedArrays + 1] = { address = address, bytes = slice }
    end

    local function rememberRetainedOwner(address, bytes, offset)
        if offset < 0 or offset + 0x78 > #bytes then return end
        if AB.readU64LEn(bytes, offset + 0x20) ~= addressPlan.storageSize or
           AB.readU64LEn(bytes, offset + 0x28) ~= 0x4000 or
           AB.readU64LEn(bytes, offset + 0x50) ~= 0x5A0 or
           AB.readU32LE(bytes, offset + 0x58) ~= 10 or
           AB.readU64LEn(bytes, offset + 0x60) ~= 14 then return end
        local array = AB.readU64LEn(bytes, offset + 0x48)
        if array < 0x100000000 or array >= 0x8000000000 or array % 8 ~= 0 then
            return
        end
        local key = ("%x"):format(address)
        if ownerSeen[key] then return end
        ownerSeen[key] = true
        local slice = {}
        for i = 1, 0x78 do slice[i] = bytes[offset + i] or 0 end
        retainedOwners[#retainedOwners + 1] = { address = address,
                                                array = array, bytes = slice }
    end

    local state = { retryable = false, pidRead = input.rootPidRead or false,
                    verified = input.verifiedIdentityTargets }
    local function lookupResult(ok, domainSession)
        return { ok = ok, domainSession = ok and domainSession or nil,
                 rootCandidateRetryable = state.retryable,
                 rootPidRead = state.pidRead,
                 verifiedIdentityTargets = ok and state.verified or nil }
    end

    local opened = ipc.openDomainSession(S)
    if not opened then return lookupResult(false, nil) end
    local domainSession = opened
    local cloneHandles = {}
    local verified = false

    local ok, err = pcall(function()
        local domainId = opened.rootObj
        if domainId == 0 or domainId > 0x4000 then
            state.retryable = false
            error(STOP, 0)
        end

        local anchor = addressPlan.target
        local captureStart = anchor - config.ROOT_CAPTURE_BACK
        local captureEnd = captureStart + config.ROOT_CAPTURE_SIZE
        local lowerStart = addressPlan.lowerWindow.proposedStart
        local startOffset = captureStart - addressPlan.addressBias
        local periodRemainder = addressPlan.readOffset % config.ROOT_CAPTURE_CHUNK

        if captureStart < 0x100000000 or
           captureEnd ~= anchor - config.ROOT_CAPTURE_GAP or
           addressPlan.lowerWindow.prefix < config.ROOT_CAPTURE_BACK or
           captureStart < lowerStart or captureEnd > anchor or
           startOffset < 0 or
           startOffset % config.ROOT_CAPTURE_CHUNK ~= periodRemainder or
           math.floor(startOffset / config.CONTROL_SIZE) * config.CONTROL_SIZE %
               config.ROOT_CAPTURE_CHUNK ~= 0 or
           startOffset + config.ROOT_CAPTURE_SIZE > addressPlan.storageSize or
           config.ROOT_CAPTURE_CHUNKS ~= 31 then
            error(STOP, 0)
        end

        local captureBuf = mem.allocPage(config.ROOT_CAPTURE_CHUNK + 0x2000)
        local domainCandidates = {}
        local candidateSeen = {}
        local overlapLength, previousTail = 0x5A0, nil

        for chunkIndex = 0, config.ROOT_CAPTURE_CHUNKS - 1 do
            local chunkOffset = startOffset + chunkIndex * config.ROOT_CAPTURE_CHUNK
            local chunkAddress = captureStart + chunkIndex * config.ROOT_CAPTURE_CHUNK
            local bucketStart = math.floor(chunkOffset / config.CONTROL_SIZE) *
                config.CONTROL_SIZE
            if bucketStart % config.ROOT_CAPTURE_CHUNK ~= 0 or
               chunkOffset % config.ROOT_CAPTURE_CHUNK ~= periodRemainder or
               chunkOffset + config.ROOT_CAPTURE_CHUNK > addressPlan.storageSize then
                error(STOP, 0)
            end
            mem.fill(captureBuf, 0xA5, config.ROOT_CAPTURE_CHUNK)
            local captureReply = ipc.ipcStorageRead(S, candidateHandle,
                chunkOffset, config.ROOT_CAPTURE_CHUNK, captureBuf)
            if captureReply.error ~= 0 then error(STOP, 0) end
            if not mem.hasByteDifferent(captureBuf,
                    config.ROOT_CAPTURE_CHUNK, 0xA5) then
                error(STOP, 0)
            end

            -- A 0x20 wrapper, 0x78 owner or 0x5A0 array can begin near the
            -- previous chunk's end. Inspect its joined boundary before the
            -- current chunk alone; the seen sets remove harmless duplicates.
            if previousTail then
                M.scanBoundaryOverlap(previousTail, captureBuf, chunkAddress,
                    addressPlan, rememberRetainedArray,
                    rememberRetainedOwner, domainCandidates, candidateSeen)
            end
            -- scan this chunk for retained arrays/owners + domain wrappers
            M.scanChunkInto(captureBuf, chunkAddress,
                config.ROOT_CAPTURE_CHUNK, addressPlan,
                rememberRetainedArray, rememberRetainedOwner,
                domainCandidates, candidateSeen)
            previousTail = {}
            for i = 0, overlapLength - 1 do
                previousTail[i + 1] = mem.rd8(captureBuf +
                    config.ROOT_CAPTURE_CHUNK - overlapLength + i)
            end

            if report and chunkIndex ==
               math.ceil(config.ROOT_CAPTURE_CHUNKS / 2) - 1 then
                report(("FSP root capture and scan in progress: %d/%d chunks; wrappers=%d; cache arrays/owners=%d/%d.")
                    :format(chunkIndex + 1, config.ROOT_CAPTURE_CHUNKS,
                            #domainCandidates, #retainedArrays, #retainedOwners))
            end
        end

        local retainedPairs = {}
        for _, ro in ipairs(retainedOwners) do
            for _, ra in ipairs(retainedArrays) do
                if ro.array == ra.address then
                    retainedPairs[#retainedPairs + 1] = {
                        array = ra.address, owner = ro.address,
                        arrayBytes = ra.bytes, ownerBytes = ro.bytes }
                end
            end
        end
        local pairMap = {}
        for _, p in ipairs(retainedPairs) do
            pairMap[("%x:%x"):format(p.array, p.owner)] = p
        end
        local nkeys = 0
        local onlyPair
        for k, p in pairs(pairMap) do nkeys = nkeys + 1 onlyPair = p end
        if nkeys == 1 then
            retainedCacheLayout = { array = onlyPair.array,
                                    owner = onlyPair.owner,
                                    arrayBytes = onlyPair.arrayBytes,
                                    ownerBytes = onlyPair.ownerBytes,
                                    captureStart = captureStart,
                                    captureEnd = captureEnd }
        end

        local groups = RL.groupDomainCandidates(domainCandidates)
        local tableMatches = {}
        for _, group in ipairs(groups) do
            if not RL.rangeContains(captureStart, config.ROOT_CAPTURE_SIZE,
                                    group.manager, 0x20) then
                -- skip
            else
                local managerRead = cache.readFsAddressBytes(S, {
                    config = config, addressPlan = addressPlan,
                    candidateHandle = candidateHandle,
                    address = group.manager, length = 0x20,
                    outputBuf = captureBuf })
                if managerRead.ok then
                    local managerCount = AB.readU32LE(managerRead.bytes, 0x10)
                    local tablePointer = AB.readU64LEn(managerRead.bytes, 0x18)
                    if managerCount == 0x4000 and
                       RL.isCanonicalPointer(tablePointer) then
                        local entryAddress = tablePointer + (domainId - 1) * 0x30
                        if RL.rangeContains(captureStart,
                                config.ROOT_CAPTURE_SIZE, entryAddress, 0x30) and
                           entryAddress + 0x30 <= tablePointer + managerCount * 0x30 then
                            local entryRead = cache.readFsAddressBytes(S, {
                                config = config, addressPlan = addressPlan,
                                candidateHandle = candidateHandle,
                                address = entryAddress, length = 0x30,
                                outputBuf = captureBuf })
                            if entryRead.ok then
                                local entryDomain = AB.readU64LEn(entryRead.bytes, 0x18)
                                local objectAddress = AB.readU64LEn(entryRead.bytes, 0x20)
                                local domainCandidate = nil
                                for _, d in ipairs(group.domains) do
                                    if d.address == entryDomain then
                                        domainCandidate = d break
                                    end
                                end
                                if domainCandidate and
                                   RL.isCanonicalPointer(objectAddress) then
                                    local wrapperRead = cache.readFsAddressBytes(S, {
                                        config = config, addressPlan = addressPlan,
                                        candidateHandle = candidateHandle,
                                        address = domainCandidate.address,
                                        length = 0x20, outputBuf = captureBuf })
                                    if wrapperRead.ok then
                                        local v0 = AB.readU64LEn(wrapperRead.bytes, 0)
                                        local v1 = AB.readU64LEn(wrapperRead.bytes, 8)
                                        local vm = AB.readU64LEn(wrapperRead.bytes, 0x18)
                                        if v0 == group.rootVptr + 0x28e0 and
                                           v1 == group.rootVptr + 0x2938 and
                                           vm == group.manager then
                                            tableMatches[#tableMatches + 1] = {
                                                domainId = domainId,
                                                entry = entryAddress,
                                                domain = domainCandidate.address,
                                                object = objectAddress,
                                                manager = group.manager,
                                                table = tablePointer,
                                                rootVptr = group.rootVptr,
                                                entryBytes = entryRead.bytes }
                                        end
                                    end
                                end
                            end
                        end
                    end
                end
            end
        end

        if #tableMatches ~= 1 then
            state.retryable = true
            error(STOP, 0)
        end

        local located = tableMatches[1]
        local rootRead = cache.readFsAddressBytes(S, {
            config = config, addressPlan = addressPlan,
            candidateHandle = candidateHandle,
            address = located.object, length = 0x40, outputBuf = captureBuf })
        if not rootRead.ok then
            state.retryable = rootRead.fatal == nil
            error(STOP, 0)
        end
        local rootBytes = rootRead.bytes
        local rootObjectVptr = AB.readU64LEn(rootBytes, 0)
        local rootRefCount = AB.readU32LE(rootBytes, 0x38)
        if rootObjectVptr ~= located.rootVptr or
           rootRefCount == 0 or rootRefCount >= 0x1000000 then
            state.retryable = true
            error(STOP, 0)
        end

        local liveBaseline = { unpack(rootBytes) }
        local expectedCount = rootRefCount + 3
        local cloneOpened = expectedCount <= 0xFFFFFFFF
        if cloneOpened then
            for _ = 1, 3 do
                local ch = ipc.cloneObject(S, opened.handle, domainId)
                if ch == 0 then cloneOpened = false break end
                cloneHandles[#cloneHandles + 1] = ch
            end
        end
        local challengeOnlyCounter = false
        if cloneOpened and #cloneHandles == 3 then
            local duringRead = cache.readFsAddressBytes(S, {
                config = config, addressPlan = addressPlan,
                candidateHandle = candidateHandle,
                address = located.object, length = 0x40,
                outputBuf = captureBuf })
            if duringRead.ok then
                local expected = { unpack(liveBaseline) }
                AB.writeU32LE(expected, 0x38, expectedCount)
                challengeOnlyCounter = AB.equal(duringRead.bytes, expected)
            end
        end
        cloneHandles = M.closeChallengeClones(S, cloneHandles)
        local cloneCloseOk = #cloneHandles == 0

        local restoredRead = cache.readFsAddressBytes(S, {
            config = config, addressPlan = addressPlan,
            candidateHandle = candidateHandle,
            address = located.object, length = 0x40, outputBuf = captureBuf })
        local challengeRestored = restoredRead.ok and
            AB.equal(restoredRead.bytes, liveBaseline)
        if not challengeRestored or not cloneCloseOk then error(STOP, 0) end
        if not challengeOnlyCounter then
            state.retryable = true
            error(STOP, 0)
        end

        local rootPid = AB.readU64LEn(liveBaseline, 0x30)
        state.pidRead = true
        if not (rootPid > 1 and rootPid < 0x1000000) then error(STOP, 0) end

        local backendResults = {}
        local function backend(name, raw, control, pidOffset)
            backendResults[#backendResults + 1] = M.inspectRootBackend(S, name,
                raw, control, pidOffset, rootPid, captureBuf, {
                    config = config, addressPlan = addressPlan,
                    candidateHandle = candidateHandle })
        end
        backend("nca", AB.readU64LEn(rootBytes, 0x10),
                AB.readU64LEn(rootBytes, 0x18), 0x20)
        backend("save", AB.readU64LEn(rootBytes, 0x20),
                AB.readU64LEn(rootBytes, 0x28), 0x28)
        local backendChecksOk = true
        for _, b in ipairs(backendResults) do
            if not (b.read and b.linksOk and b.vptrShapeOk and b.pidOk and b.stable) then
                backendChecksOk = false
            end
        end

        local rootFinalRead = cache.readFsAddressBytes(S, {
            config = config, addressPlan = addressPlan,
            candidateHandle = candidateHandle,
            address = located.object, length = 0x40, outputBuf = captureBuf })
        local rootStable = rootFinalRead.ok and
            AB.equal(rootFinalRead.bytes, liveBaseline)

        verified = state.pidRead and rootPid > 1 and challengeOnlyCounter and
                   challengeRestored and cloneCloseOk and rootStable and
                   #backendResults == 2 and backendChecksOk
        if verified then
            state.verified = {
                domainId = domainId,
                retainedCache = retainedCacheLayout,
                domainLayout = {
                    domainId = located.domainId, entry = located.entry,
                    domain = located.domain, object = located.object,
                    manager = located.manager, table = located.table,
                    rootVptr = located.rootVptr,
                    entryBytes = located.entryBytes,
                    captureStart = captureStart, captureEnd = captureEnd },
                fields = {
                    { name = "root", object = located.object,
                      objectSize = 0x40, pidOffset = 0x30,
                      before = rootPid,
                      beforeBytes = { unpack(liveBaseline) } },
                    { name = "nca", object = backendResults[1].address,
                      objectSize = 0x60, pidOffset = 0x20,
                      before = backendResults[1].pid,
                      beforeBytes = { unpack(backendResults[1].bytes) } },
                    { name = "save", object = backendResults[2].address,
                      objectSize = 0x60, pidOffset = 0x28,
                      before = backendResults[2].pid,
                      beforeBytes = { unpack(backendResults[2].bytes) } } } }
        end
    end)

    local unexpected = not ok and err ~= STOP
    if unexpected then
        -- An unexpected Lua/IPC error is not a license to scan another
        -- candidate while an alias or challenge handle may be live.
        state.retryable = false
    end
    local stillOpen = M.closeChallengeClones(S, cloneHandles)
    if #stillOpen > 0 then
        error("root challenge clone close unverified", 0)
    end
    if unexpected then
        local didClose, rc = pcall(S.close, domainSession.handle)
        if not didClose or rc % 4294967296 ~= 0 then
            error("root scan failed; domain session close unverified: " ..
                  tostring(err), 0)
        end
        error("root scan failed: " .. tostring(err), 0)
    end
    if not verified then
        if domainSession then
            local didClose, rc = pcall(S.close, domainSession.handle)
            if not didClose or rc % 4294967296 ~= 0 then
                error("root domain session close unverified", 0)
            end
        end
        domainSession = nil
    end
    return lookupResult(verified, domainSession)
end

-- scanRootDomainChunk + retained scan, fused (scan.mjs:131-164, 689-785).
function M.scanChunkInto(buffer, chunkAddress, chunkLength, addressPlan,
                         rememberArray, rememberOwner, candidates, seen)
    for offset = 0, chunkLength - 0x20, 8 do
        local candidateAddress = chunkAddress + offset
        -- owner check first (stricter guards, same aligned pass)
        if offset + 0x78 <= chunkLength and
           mem.rd64n(buffer + offset + 0x20) == addressPlan.storageSize and
           mem.rd64n(buffer + offset + 0x28) == 0x4000 and
           mem.rd64n(buffer + offset + 0x50) == 0x5A0 and
           mem.rd32(buffer + offset + 0x58) == 10 and
           mem.rd64n(buffer + offset + 0x60) == 14 then
            local bytes = {}
            for i = 0, 0x77 do bytes[i + 1] = mem.rd8(buffer + offset + i) end
            rememberOwner(candidateAddress, bytes, 0)
        end
        -- retained array check
        local first = mem.rd64n(buffer + offset)
        if offset + 0x5A0 <= chunkLength then
            -- compare against plan header words via parts
            local h0, l0 = mem.rd64(buffer + offset)
            local h1, l1 = mem.rd64(buffer + offset + 8)
            local p0, q0 = AB.readU64LE(addressPlan.bytes, 0)
            local p1, q1 = AB.readU64LE(addressPlan.bytes, 8)
            if mem.u64eq(h0, l0, p0, q0) and mem.u64eq(h1, l1, p1, q1) and
               mem.rd8(buffer + offset + 0x10) == 0 and
               mem.rd64n(buffer + offset + 0x18) == 0 and
               mem.rd64n(buffer + offset + 0x20) == 0 and
               mem.rd64n(buffer + offset + 0x28) == 0 then
                local bytes = {}
                for i = 0, 0x59F do bytes[i + 1] = mem.rd8(buffer + offset + i) end
                rememberArray(candidateAddress, bytes, 0)
            end
        end
        -- domain wrapper check
        if first >= 0x28E0 and RL.isCanonicalPointer(first) then
            local second = mem.rd64n(buffer + offset + 8)
            if second - first == 0x58 then
                local vptrPairRoot = first - 0x28E0
                if RL.isCanonicalPointer(second) and
                   RL.isCanonicalPointer(vptrPairRoot) and
                   vptrPairRoot + 0x5880 < 0x8000000000 then
                    local manager = mem.rd64n(buffer + offset + 0x18)
                    local cand = RL.makeDomainCandidate(candidateAddress, first,
                        second, manager,
                        { domainVptrDelta = 0x58, rootVptrDelta = 0x28E0 })
                    if cand and cand.rootVptr + 0x5880 < 0x8000000000 then
                        local key = ("%x:%x:%x"):format(cand.address,
                            cand.rootVptr, cand.manager)
                        if not seen[key] then
                            seen[key] = true
                            candidates[#candidates + 1] = cand
                        end
                    end
                end
            end
        end
    end
end

function M.scanBoundaryOverlap(previousTail, currentBuf, currentAddress,
                               addressPlan, rememberArray, rememberOwner,
                               candidates, seen)
    local n = 0x5A0
    if not previousTail or #previousTail ~= n then return end
    local joined = mem.allocPage(2 * n + 0x100)
    for i = 0, n - 1 do
        mem.wr8(joined + i, previousTail[i + 1])
        mem.wr8(joined + n + i, mem.rd8(currentBuf + i))
    end
    M.scanChunkInto(joined, currentAddress - n, 2 * n, addressPlan,
                    rememberArray, rememberOwner, candidates, seen)
end

-- inspectRootBackend (scan.mjs:811-854).
function M.inspectRootBackend(S, name, raw, control, pidOffset, rootPid,
                              outputBuf, input)
    local expectedPidOffset = (name == "nca") and 0x20 or 0x28
    local linksOk = expectedPidOffset == pidOffset and
        RL.isCanonicalPointer(raw) and RL.isCanonicalPointer(control) and
        raw == control + 0x18
    if not linksOk then
        return { name = name, read = false, linksOk = false,
                 vptrShapeOk = false, pidOk = false, stable = false }
    end
    local read1 = cache.readFsAddressBytes(S, {
        config = input.config, addressPlan = input.addressPlan,
        candidateHandle = input.candidateHandle,
        address = raw, length = 0x60, outputBuf = outputBuf })
    if not read1.ok then
        return { name = name, read = false, linksOk = true,
                 vptrShapeOk = false, pidOk = false, stable = false }
    end
    local vptr = AB.readU64LEn(read1.bytes, 0)
    if not RL.isCanonicalPointer(vptr) then
        return { name = name, read = true, linksOk = true,
                 vptrShapeOk = false, pidOk = false, stable = false }
    end
    local pid = AB.readU64LEn(read1.bytes, pidOffset)
    local pidOk = pid > 0 and pid < 0x1000000 and (pid == rootPid or pid == 1)
    local read2 = cache.readFsAddressBytes(S, {
        config = input.config, addressPlan = input.addressPlan,
        candidateHandle = input.candidateHandle,
        address = raw, length = 0x60, outputBuf = outputBuf })
    local stable = read2.ok and AB.equal(read2.bytes, read1.bytes)
    return { name = name, address = raw, read = true, linksOk = linksOk,
             vptrShapeOk = true, pidOk = pidOk, stable = stable,
             vptr = vptr, pid = pid, bytes = { unpack(read1.bytes) } }
end

return M
