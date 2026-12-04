-- fs_reservation.lua — port of CivSwitchFS src/core/wave/reservation.js.
-- 59 cmd-1200 objects per wave on a fresh domain session, validated against
-- the cmd-1009 allocation counters (field 5), wrapped in one outer object.
local mem = require("bl.fs_mem")
local ipc = require("bl.fs_ipc")

local M = { SFCI = ipc.SFCI }

-- readAllocationCounters (reservation.js:6-18): cmd 1009, 16x u64, 2 passes.
function M.readAllocationCounters(S, session, pktBuf)
    local latest = nil
    for _ = 1, 2 do
        ipc.prepPacket(pktBuf, 4, 8, { {16, M.SFCI}, {24, 1009} })
        S.send(session, pktBuf, 0x1000)
        local reply = ipc.cmifReply(pktBuf)
        if reply.result ~= 0 then return nil end
        latest = {}
        for i = 0, 15 do
            latest[i + 1] = mem.rd64n(pktBuf + reply.data + i * 8)
        end
    end
    return latest
end

-- closeDomainObjectNow (reservation.js:21-28): type-2 domain message.
function M.closeDomainObjectNow(S, sessionHandle, objectId, pktBuf)
    if sessionHandle == 0 or objectId == 0 then return 0xFFFFFFFF end
    ipc.prepPacket(pktBuf, 4, 8, {})
    mem.wr8(pktBuf + 0x10, 2)
    mem.wr32(pktBuf + 0x14, objectId)
    mem.wr32(pktBuf + 0x1C, 0)
    return S.send(sessionHandle, pktBuf, 0x1000) % 4294967296
end

local function closeUnwrapped(S, sessionHandle, rootCopy, ids, pktBuf)
    for i = #ids, 1, -1 do
        M.closeDomainObjectNow(S, sessionHandle, ids[i], pktBuf)
    end
    if rootCopy ~= 0 then S.close(rootCopy) end
    if sessionHandle ~= 0 then S.close(sessionHandle) end
end

-- openReservationGroup (reservation.js:47-194).
function M.openReservationGroup(S, readerSession, pktBuf, count)
    count = count or 59
    local expectedAllocation = count * 208
    local maxGroupAttempts = 3

    for attempt = 1, maxGroupAttempts do
        local sessionHandle = ipc.openFspSession(S)
        if sessionHandle == 0 then
            return { ok = false, error = "open fsp-srv" }
        end

        ipc.prepPacket(pktBuf, 5, 8, { {16, M.SFCI}, {24, 0}, {32, 0} })
        S.send(sessionHandle, pktBuf, 0x1000)
        local converted = ipc.cmifReply(pktBuf)
        local rootObj = 0
        if converted.result == 0 then
            rootObj = mem.rd32(pktBuf + converted.data)
        end
        if rootObj == 0 then
            S.close(sessionHandle)
            return { ok = false, error = "ConvertToDomain SFCO=" ..
                mem.hex32(converted.result) }
        end

        ipc.prepPacket(pktBuf, 5, 9, { {16, M.SFCI}, {24, 1}, {32, rootObj} })
        S.send(sessionHandle, pktBuf, 0x1000)
        local copiedRoot = ipc.cmifReply(pktBuf)
        local rootCopy = 0
        if copiedRoot.result == 0 and #copiedRoot.moves > 0 then
            rootCopy = copiedRoot.moves[1]
        end
        if rootCopy == 0 then
            S.close(sessionHandle)
            return { ok = false, error = "CopyFromCurrentDomain SFCO=" ..
                mem.hex32(copiedRoot.result) }
        end

        local before = M.readAllocationCounters(S, readerSession, pktBuf)
        if before == nil then
            S.close(rootCopy)
            S.close(sessionHandle)
            return { ok = false, attempts = attempt,
                error = "allocation counters unavailable before reservations" }
        end

        local ids = {}
        local failures = {}
        local successCount = 0
        for i = 0, count - 1 do
            ipc.prepPacket(pktBuf, 4, 12, {
                {16, 1}, {18, 0x10}, {20, rootObj},
                {32, M.SFCI}, {40, 1200} })
            mem.wr16(pktBuf + 0x12, 16)
            local transport = S.send(sessionHandle, pktBuf, 0x1000)
            if transport ~= 0 then
                if #failures < 4 then
                    failures[#failures + 1] = ("#%d:transport=%s"):format(
                        i, mem.hex32(transport))
                end
            else
                local result = mem.rd32(pktBuf + 0x28)
                local objectCount = mem.rd32(pktBuf + 0x10)
                local objectId = mem.rd32(pktBuf + 0x30)
                if result == 0 and objectCount == 1 and objectId ~= 0 then
                    successCount = successCount + 1
                    ids[#ids + 1] = objectId
                elseif #failures < 4 then
                    failures[#failures + 1] = ("#%d:sfco=%s,objects=%d,id=%s")
                        :format(i, mem.hex32(result), objectCount,
                                mem.hex32(objectId))
                end
            end
        end

        local held = M.readAllocationCounters(S, readerSession, pktBuf)
        local allocationDelta = (before and held) and (before[6] - held[6]) or nil
        local complete = successCount == count and #ids == count and #failures == 0

        if not complete or held == nil then
            closeUnwrapped(S, sessionHandle, rootCopy, ids, pktBuf)
            if not complete and attempt < maxGroupAttempts then
                -- retry with a fresh session
            else
                return { ok = false, attempts = attempt, reserved = successCount,
                         failures = failures, before = before, held = held,
                         allocationDelta = allocationDelta,
                         error = not complete and
                             ("cmd-1200 reservations=%d/%d failures=%d after %d attempts")
                                 :format(successCount, count, #failures, attempt)
                             or "allocation counters unavailable" }
            end
        else
            if allocationDelta ~= expectedAllocation then
                closeUnwrapped(S, sessionHandle, rootCopy, ids, pktBuf)
                if attempt < maxGroupAttempts then
                    -- retry
                else
                    return { ok = false, attempts = attempt,
                             reserved = successCount, failures = failures,
                             before = before, held = held,
                             allocationDelta = allocationDelta,
                             error = ("allocation delta=0x%x expected=0x%x after %d attempts")
                                 :format(allocationDelta, expectedAllocation, attempt) }
                end
            else
                ipc.prepPacket(pktBuf, 5, 8, { {16, M.SFCI}, {24, 0}, {32, 0} })
                S.send(sessionHandle, pktBuf, 0x1000)
                local wrapped = ipc.cmifReply(pktBuf)
                local outer = 0
                if wrapped.result == 0 then
                    outer = mem.rd32(pktBuf + wrapped.data)
                end
                if outer == 0 then
                    closeUnwrapped(S, sessionHandle, rootCopy, ids, pktBuf)
                    return { ok = false, error = "group wrap SFCO=" ..
                        mem.hex32(wrapped.result), reserved = successCount,
                        failures = failures, before = before, held = held,
                        allocationDelta = allocationDelta, attempts = attempt }
                end
                return { ok = true, session = sessionHandle, root = rootObj,
                         rootCopy = rootCopy, outer = outer,
                         reserved = successCount, failures = failures,
                         before = before, held = held,
                         allocationDelta = allocationDelta, attempts = attempt }
            end
        end
    end
    return { ok = false, error = "reservation accounting retries exhausted" }
end

-- closeReservationGroup (reservation.js:197-203).
function M.closeReservationGroup(S, group, outerStillOpen, pktBuf)
    if not group then return end
    if group.session ~= 0 and outerStillOpen and group.outer ~= 0 then
        M.closeDomainObjectNow(S, group.session, group.outer, pktBuf)
    end
    if group.rootCopy ~= 0 then S.close(group.rootCopy) end
    if group.session ~= 0 then S.close(group.session) end
end

return M
