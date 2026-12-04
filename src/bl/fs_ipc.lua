-- fs_ipc.lua — HIPC/CMIF IPC over the SDK dispatcher.
-- Port of CivSwitchFS src/core/ipc/{transport,decode,domain,sessions,storage,
-- filesystem,scratch}.js and the IPC pieces of helpers/util.mjs.
--
-- The send primitive is the SDK's own dispatcher (Balatro sdk rva 0x145cc0,
-- P2-verified): dispatcher(handle, buf, size) — the exact analog of
-- CivSwitch transport.js:35-37 sendIPC (Civ7 sdk+0x14ba90). It works from any
-- thread, heap buffer included (svc #0x22 path), which is what the raw worker
-- threads need.
local mem = require("bl.fs_mem")

local M = { SFCI = 0x49434653, SFCO = 0x4F434653 }

-- ---------------------------------------------------------------- transport

-- prepPacket (transport.js:9-15): zero 0x200 bytes, write HIPC words.
function M.prepPacket(buf, tag0, tag1, words)
    mem.fill(buf, 0, 0x200)
    mem.wr32(buf, tag0 % 4294967296)
    mem.wr32(buf + 4, tag1 % 4294967296)
    for _, w in ipairs(words or {}) do
        mem.wr32(buf + w[1], w[2] % 4294967296)
    end
end

-- writeXDesc (transport.js:22-31).
function M.writeXDesc(buf, descOffset, dataAddr, dataSize, descriptorIndex)
    descriptorIndex = descriptorIndex or 0
    local addrLow = dataAddr % 4294967296
    local addr3235 = math.floor(dataAddr / 4294967296) % 16
    local addr3638 = math.floor(dataAddr / 68719476736) % 8
    local word0 = (dataSize * 65536 + addr3638 * 64 + addr3235 * 4096 +
                   (descriptorIndex % 64)) % 4294967296
    mem.wr32(buf + descOffset, word0)
    mem.wr32(buf + descOffset + 4, addrLow)
end

-- B/A descriptor word2 (map-alias / send-alias flags; filesystem.js:112-117).
local function descWord2(bufAddr, size, mode)
    local addrLo36 = math.floor(bufAddr / 68719476736) % 8   -- bits 36..38
    local addrLo32 = math.floor(bufAddr / 4294967296) % 16   -- bits 32..35
    local sizeHi = math.floor(size / 4294967296) % 16
    return (mode + addrLo36 * 4 + sizeHi * 16777216 + addrLo32 * 268435456) %
           4294967296
end
M.descWord2 = descWord2

-- cmifReply (decode.js:4-23).
function M.cmifReply(buf)
    local function U32(o) return mem.rd32(buf + o) end
    local t0, t1 = U32(0), U32(4)
    local at = 8
    local copies, moves = {}, {}
    if math.floor(t1 / 2147483648) ~= 0 then
        local sp = U32(8) at = 12
        if sp % 2 == 1 then at = at + 8 end
        local n = math.floor(sp / 2) % 16
        for i = 0, n - 1 do copies[#copies + 1] = U32(at + 4 * i) end
        at = at + n * 4
        n = math.floor(sp / 32) % 16
        for i = 0, n - 1 do moves[#moves + 1] = U32(at + 4 * i) end
        at = at + n * 4
    end
    at = at + (math.floor(t0 / 65536) % 16) * 8
    at = at + ((math.floor(t0 / 1048576) % 16) + (math.floor(t0 / 16777216) % 16)
        + (math.floor(t0 / 268435456) % 15)) * 12
    at = (at + 15) - ((at + 15) % 16)
    -- A transport failure leaves the request buffer's SFCI in place. Never
    -- interpret its zeroed result field as a successful SFCO reply.
    if U32(at) ~= M.SFCO then
        return { at = at, result = 0xFFFFFFFF, data = at + 16,
                 copies = {}, moves = {}, badMagic = U32(at) }
    end
    return { at = at, result = U32(at + 8), data = at + 16,
             copies = copies, moves = moves }
end

-- ---------------------------------------------------------------- sessions

-- ConnectToNamedPort only accepts kernel ports such as "sm:". `fsp-srv` is
-- registered with SM, so ask sm: cmd 1 for its moved session handle after
-- SM RegisterClient (cmd 0, send_pid). This matches libounce sm.c and the
-- CivSwitchFS SM_Initialize/SM_GetService sequence.
local function getFspServiceFromSm(S)
    local out = mem.allocPage(0x20)
    local name = mem.allocPage(0x20)
    mem.wr32(out, 0)
    mem.writeStr(name, "sm:")
    local rc = S.connect_named_port(out, name)
    if rc ~= 0 then
        return 0, ("ConnectToNamedPort(sm:) rc=%s"):format(mem.hex32(rc))
    end
    local sm = mem.rd32(out)
    if sm == 0 then return 0, "sm: returned no handle" end

    local ok, handle, why = pcall(function()
        local reg = mem.allocPage(0x2000)
        M.prepPacket(reg, 4, 10 + 2147483648, {})
        mem.wr32(reg + 8, 1)      -- special header: send PID
        mem.wr64(reg + 0xC, 0)   -- PID placeholder
        mem.wr32(reg + 0x20, M.SFCI)
        mem.wr32(reg + 0x28, 0)  -- SM RegisterClient
        local transport = S.send(sm, reg, 0x1000)
        if transport ~= 0 then
            return 0, "SM RegisterClient transport " .. mem.hex32(transport)
        end
        local reply = M.cmifReply(reg)
        if reply.result ~= 0 then
            return 0, "SM RegisterClient result " .. mem.hex32(reply.result)
        end

        local get = mem.allocPage(0x2000)
        M.prepPacket(get, 4, 10, {}) -- 8 CMIF words + 8-byte service name
        mem.wr32(get + 0x10, M.SFCI)
        mem.wr32(get + 0x18, 1)     -- SM GetServiceHandle
        local serviceName = "fsp-srv"
        for i = 1, 8 do
            mem.wr8(get + 0x20 + i - 1, serviceName:byte(i) or 0)
        end
        transport = S.send(sm, get, 0x1000)
        if transport ~= 0 then
            return 0, "SM GetService transport " .. mem.hex32(transport)
        end
        reply = M.cmifReply(get)
        if reply.result ~= 0 or #reply.moves ~= 1 or #reply.copies ~= 0 then
            for _, h in ipairs(reply.moves) do S.close(h) end
            for _, h in ipairs(reply.copies) do S.close(h) end
            return 0, "SM GetService refused or returned unexpected handles"
        end
        return reply.moves[1]
    end)
    local closed, closeRc = pcall(S.close, sm)
    if not closed or closeRc % 4294967296 ~= 0 then
        if ok and handle and handle ~= 0 then S.close(handle) end
        return 0, "SM session close failed"
    end
    if not ok then return 0, "SM request exception: " .. tostring(handle) end
    return handle, why
end

-- openFspSession (sessions.js:8-30): SM GetService("fsp-srv") +
-- SetCurrentProcess (cmd 1, send_pid).
function M.openFspSession(S)
    local handle, why = getFspServiceFromSm(S)
    if handle == 0 then return 0, why end
    local buf = mem.allocPage(0x2000)
    M.prepPacket(buf, 4, (10 + 2147483648), {})
    mem.wr32(buf + 8, 1)
    mem.wr64(buf + 0xC, 0)
    mem.wr32(buf + 0x20, M.SFCI)
    mem.wr32(buf + 0x28, 1)
    local transport = S.send(handle, buf, 0x1000)
    if transport ~= 0 then
        S.close(handle)
        return 0, ("SetCurrentProcess transport=%s"):format(mem.hex32(transport))
    end
    local reply = M.cmifReply(buf)
    if reply.result ~= 0 then
        S.close(handle)
        return 0, ("SetCurrentProcess result=%s"):format(mem.hex32(reply.result))
    end
    return handle
end

-- cloneObject (sessions.js:35-46): CopyFromCurrentDomain (control cmd 1).
function M.cloneObject(S, sessionHandle, domainObjId)
    local buf = mem.allocPage(0x2000)
    M.prepPacket(buf, 5, 9, {
        {16, M.SFCI}, {24, 1}, {32, domainObjId} })
    S.send(sessionHandle, buf, 0x1000)
    local reply = M.cmifReply(buf)
    if reply.result ~= 0 or #reply.moves == 0 then return 0 end
    return reply.moves[1]
end

-- CloseObject on a domain session (not a kernel handle close). The plain
-- IFileSystem clone has its own handle; this releases the original domain id.
function M.closeDomainObject(S, sessionHandle, objectId)
    if not sessionHandle or sessionHandle == 0 or not objectId or objectId == 0 then
        return 0xFFFFFFFF
    end
    local pkt = mem.allocPage(0x2000)
    M.prepPacket(pkt, 4, 8, {})
    mem.wr8(pkt + 0x10, 2)
    mem.wr32(pkt + 0x14, objectId)
    mem.wr32(pkt + 0x1C, 0)
    return S.send(sessionHandle, pkt, 0x1000) % 4294967296
end

-- openDomainSession (sessions.js:51-65): fsp-srv + ConvertCurrentObjectToDomain.
function M.openDomainSession(S)
    local h = M.openFspSession(S)
    if h == 0 then return nil end
    local buf = mem.allocPage(0x2000)
    M.prepPacket(buf, 5, 8, {})
    mem.wr32(buf + 0x10, M.SFCI)
    mem.wr32(buf + 0x18, 0)  -- cmd 0 = ConvertCurrentObjectToDomain
    S.send(h, buf, 0x1000)
    if mem.rd32(buf + 0x10) ~= M.SFCO then S.close(h) return nil end
    local reply = M.cmifReply(buf)
    if reply.result ~= 0 then S.close(h) return nil end
    local root = mem.rd32(buf + reply.data)
    return { handle = h, rootObj = root }
end

-- ------------------------------------------------------------------ domain

-- sendDomainCmd (domain.js:14-34).
function M.sendDomainCmd(S, handle, targetObj, cmdId, buf, inputFn, inputBytes)
    inputBytes = inputBytes or 0
    local sfciPayload = 16 + inputBytes
    mem.fill(buf, 0, 0x200)
    mem.wr32(buf, 4)
    mem.wr32(buf + 4, 12 + math.ceil(inputBytes / 4))
    mem.wr32(buf + 0x10, 1 + sfciPayload * 65536)
    mem.wr32(buf + 0x14, targetObj)
    mem.wr32(buf + 0x20, M.SFCI)
    mem.wr32(buf + 0x28, cmdId)
    if inputFn then inputFn() end
    local transport = S.send(handle, buf, 0x1000)
    if mem.rd32(buf + 0x20) ~= M.SFCO then
        return { ok = false, result = 0xFFFFFFFF, transport = transport, objCount = 0 }
    end
    return { ok = true, result = mem.rd32(buf + 0x28), transport = transport,
             objCount = mem.rd32(buf + 0x10) }
end

-- readDomainObjects (domain.js:38-45).
function M.readDomainObjects(buf, objCount, dataSize)
    local objs = {}
    local off = 0x30 + (dataSize or 0)
    for i = 0, math.min(objCount, 8) - 1 do
        objs[#objs + 1] = mem.rd32(buf + off + i * 4)
    end
    return objs
end

-- ----------------------------------------------------------------- storage

-- openContentStorage (storage.js:5-16): cmd 200.
function M.openContentStorage(S, rootSession)
    local pkt = mem.allocPage(0x2000)
    M.prepPacket(pkt, 4, 8, { {16, M.SFCI}, {24, 200} })
    S.send(rootSession, pkt, 0x1000)
    local reply = M.cmifReply(pkt)
    if reply.result ~= 0 or #reply.moves ~= 1 then
        for _, h in ipairs(reply.moves) do S.close(h) end
        for _, h in ipairs(reply.copies) do S.close(h) end
        return 0
    end
    return reply.moves[1]
end

-- ipcStorageInvalidate (storage.js:28-44): OperateRange op 2.
function M.ipcStorageInvalidate(S, storageHandle, offset, size)
    local pkt = mem.allocPage(0x2000)
    M.prepPacket(pkt, 4, 0x0E, {})
    mem.wr32(pkt + 0x10, M.SFCI)
    mem.wr32(pkt + 0x18, 5)
    mem.wr32(pkt + 0x20, 2)
    mem.wr64(pkt + 0x28, offset)
    mem.wr64(pkt + 0x30, size)
    local transport = S.send(storageHandle, pkt, 0x1000)
    if transport ~= 0 then return { error = transport, transport = transport } end
    local reply = M.cmifReply(pkt)
    return { error = reply.result, transport = 0 }
end

-- ipcStorageGetSize (storage.js:47-56).
function M.ipcStorageGetSize(S, storageHandle)
    local pkt = mem.allocPage(0x2000)
    M.prepPacket(pkt, 4, 8, { {16, M.SFCI}, {24, 4} })
    S.send(storageHandle, pkt, 0x1000)
    local reply = M.cmifReply(pkt)
    if reply.result ~= 0 then return { error = reply.result, size = 0 } end
    local lo = mem.rd32(pkt + reply.data)
    local hi = mem.rd32(pkt + reply.data + 4)
    return { error = 0, size = hi * 4294967296 + lo }
end

-- ipcStorageRead (storage.js:61-86): cmd 0, B descriptor, map-alias mode 1.
function M.ipcStorageRead(S, storageHandle, offset, size, outputBuf)
    local pkt = mem.allocPage(0x2000)
    M.prepPacket(pkt, 4 + 16777216, 0x0C, {})
    mem.wr32(pkt + 8, size % 4294967296)
    mem.wr32(pkt + 12, outputBuf % 4294967296)
    mem.wr32(pkt + 16, descWord2(outputBuf, size, 1))
    mem.wr32(pkt + 0x20, M.SFCI)
    mem.wr32(pkt + 0x28, 0)
    mem.wr64(pkt + 0x30, offset)
    mem.wr64(pkt + 0x38, size)
    local transport = S.send(storageHandle, pkt, 0x1000)
    if transport ~= 0 then
        return { error = transport, canonicalError = nil, transport = transport }
    end
    local reply = M.cmifReply(pkt)
    return { error = reply.result,
             canonicalError = reply.result % 0x3FFFFF,
             transport = transport }
end

-- ipcStorageWrite (storage.js:92-122): cmd 1, A/send descriptor mode 1.
function M.ipcStorageWrite(S, storageHandle, offset, inputBuf, size)
    if offset < 0 or offset >= 9223372036854775808 or
       inputBuf < 0 or inputBuf >= 549755813888 or
       size <= 0 or size >= 4294967291 then
        return { error = 0xFFFFFFFF, canonicalError = 0xFFFFFFFF, transport = 0 }
    end
    local pkt = mem.allocPage(0x2000)
    M.prepPacket(pkt, 4 + 1048576, 0x0C, {})
    mem.wr32(pkt + 0x08, size % 4294967296)
    mem.wr32(pkt + 0x0C, inputBuf % 4294967296)
    mem.wr32(pkt + 0x10, descWord2(inputBuf, size, 1))
    mem.wr32(pkt + 0x20, M.SFCI)
    mem.wr32(pkt + 0x28, 1)
    mem.wr64(pkt + 0x30, offset)
    mem.wr64(pkt + 0x38, size)
    local transport = S.send(storageHandle, pkt, 0x1000)
    local reply = M.cmifReply(pkt)
    return { error = reply.result,
             canonicalError = reply.result % 0x3FFFFF,
             transport = transport }
end

-- cloneFsSession (storage.js:126-135): Control cmd 2 CloneCurrentObject.
function M.cloneFsSession(S, sourceHandle)
    local pkt = mem.allocPage(0x2000)
    M.prepPacket(pkt, 5, 8, { {16, M.SFCI}, {24, 2}, {32, 0} })
    S.send(sourceHandle, pkt, 0x1000)
    local reply = M.cmifReply(pkt)
    if reply.result ~= 0 or #reply.moves == 0 then return 0 end
    return reply.moves[1]
end

-- -------------------------------------------------------------- filesystem

-- GetEntryType (filesystem.js:24-36).
function M.ipcGetEntryType(S, handle, path)
    local pathBuf = mem.allocPage(0x1000)
    mem.writeStr(pathBuf, path)
    local buf = mem.allocPage(0x2000)
    M.prepPacket(buf, 4 + 65536, 8, {})
    M.writeXDesc(buf, 8, pathBuf, #path + 1)
    mem.wr32(buf + 0x10, M.SFCI)
    mem.wr32(buf + 0x18, 7)
    S.send(handle, buf, 0x1000)
    local reply = M.cmifReply(buf)
    if reply.result ~= 0 then return { error = reply.result, type = -1 } end
    return { error = 0, type = mem.rd32(buf + reply.data) }
end

function M.ipcGetEntryTypeChecked(S, handle, path)
    local pathBuf = mem.allocPage(0x1000)
    local buf = mem.allocPage(0x2000)
    mem.writeStr(pathBuf, path)
    M.prepPacket(buf, 4 + 65536, 8, {})
    M.writeXDesc(buf, 8, pathBuf, #path + 1)
    mem.wr32(buf + 0x10, M.SFCI)
    mem.wr32(buf + 0x18, 7)
    local transport = S.send(handle, buf, 0x1000)
    if transport ~= 0 then return { transport = transport, result = nil, type = -1 } end
    local reply = M.cmifReply(buf)
    return { transport = transport, result = reply.result,
             type = reply.result == 0 and mem.rd32(buf + reply.data) or -1 }
end

-- FreeSpace (filesystem.js:6-21).
function M.ipcFreeSpace(S, handle, path)
    path = path or "/"
    local pathBuf = mem.allocPage(0x1000)
    mem.writeStr(pathBuf, path)
    local buf = mem.allocPage(0x2000)
    M.prepPacket(buf, 4 + 65536, 8, {})
    M.writeXDesc(buf, 8, pathBuf, #path + 1)
    mem.wr32(buf + 0x10, M.SFCI)
    mem.wr32(buf + 0x18, 11)
    S.send(handle, buf, 0x1000)
    local reply = M.cmifReply(buf)
    if reply.result ~= 0 then return { error = reply.result, bytes = -1 } end
    local lo = mem.rd32(buf + reply.data)
    local hi = mem.rd32(buf + reply.data + 4)
    return { error = 0, bytes = hi * 4294967296 + lo }
end

-- CreateDirectory (filesystem.js:198-208).
function M.ipcCreateDirectory(S, handle, path)
    local pathBuf = mem.allocPage(0x1000)
    local pkt = mem.allocPage(0x2000)
    mem.writeStr(pathBuf, path)
    M.prepPacket(pkt, 4 + 65536, 8, {})
    M.writeXDesc(pkt, 8, pathBuf, #path + 1)
    mem.wr32(pkt + 0x10, M.SFCI)
    mem.wr32(pkt + 0x18, 2)
    S.send(handle, pkt, 0x1000)
    return M.cmifReply(pkt).result
end

-- CreateFile (filesystem.js:211-224).
function M.ipcCreateFile(S, handle, path, size)
    local pathBuf = mem.allocPage(0x1000)
    local pkt = mem.allocPage(0x2000)
    mem.writeStr(pathBuf, path)
    M.prepPacket(pkt, 4 + 65536, 0x0C, {})
    M.writeXDesc(pkt, 8, pathBuf, #path + 1)
    mem.wr32(pkt + 0x10, M.SFCI)
    mem.wr32(pkt + 0x18, 0)
    mem.wr32(pkt + 0x20, 0)
    mem.wr32(pkt + 0x24, 0)
    mem.wr64(pkt + 0x28, size or 0)
    S.send(handle, pkt, 0x1000)
    return M.cmifReply(pkt).result
end

-- OpenFile (filesystem.js:227-240).
function M.ipcOpenFile(S, handle, path, mode)
    local pathBuf = mem.allocPage(0x1000)
    local pkt = mem.allocPage(0x2000)
    mem.writeStr(pathBuf, path)
    M.prepPacket(pkt, 4 + 65536, 9, {})
    M.writeXDesc(pkt, 8, pathBuf, #path + 1)
    mem.wr32(pkt + 0x10, M.SFCI)
    mem.wr32(pkt + 0x18, 8)
    mem.wr32(pkt + 0x20, mode)
    S.send(handle, pkt, 0x1000)
    local reply = M.cmifReply(pkt)
    if reply.result == 0 and #reply.moves > 0 then return reply.moves[1] end
    return 0
end

-- Read a tiny marker from the filesystem cmd51 actually opened. The account
-- UID alone selects a save, but it does not prove that save is the package
-- whose LÖVE virtual root supplied our config. Check exact bytes before any
-- /hole write. This IFile path is read-only and always closes its handle.
function M.ipcReadSmallFileExact(S, fsHandle, path, expected)
    if type(expected) ~= "string" or #expected == 0 or #expected > 0x1000 then
        return false, "invalid expected marker"
    end
    local file = M.ipcOpenFile(S, fsHandle, path, 1)
    if file == 0 then return false, "marker file open failed" end
    local ok, reason = pcall(function()
        local sizePkt = mem.allocPage(0x2000)
        M.prepPacket(sizePkt, 4, 8, { {16, M.SFCI}, {24, 4} })
        local transport = S.send(file, sizePkt, 0x1000)
        if transport ~= 0 then return "marker size transport failed" end
        local sizeReply = M.cmifReply(sizePkt)
        if sizeReply.result ~= 0 then return "marker size result failed" end
        local size = mem.rd64n(sizePkt + sizeReply.data)
        if size ~= #expected then return "marker size differs" end

        local out = mem.allocPage(0x1000)
        local pkt = mem.allocPage(0x2000)
        M.prepPacket(pkt, 4 + 16777216, 14, {})
        mem.wr32(pkt + 8, size)
        mem.wr32(pkt + 12, out % 4294967296)
        mem.wr32(pkt + 16, descWord2(out, size, 1))
        mem.wr32(pkt + 0x20, M.SFCI)
        mem.wr32(pkt + 0x28, 0) -- IFile::Read
        mem.wr32(pkt + 0x30, 0) -- read option + padding
        mem.wr64(pkt + 0x38, 0) -- offset
        mem.wr64(pkt + 0x40, size)
        transport = S.send(file, pkt, 0x1000)
        if transport ~= 0 then return "marker read transport failed" end
        local reply = M.cmifReply(pkt)
        if reply.result ~= 0 or mem.rd64n(pkt + reply.data) ~= size then
            return "marker read result/length failed"
        end
        for i = 1, size do
            if mem.rd8(out + i - 1) ~= expected:byte(i) then
                return "marker contents differ"
            end
        end
        return nil
    end)
    local closed, closeResult = pcall(S.close, file)
    if not closed or closeResult % 4294967296 ~= 0 then
        return false, "marker handle close failed"
    end
    if not ok then return false, "marker read exception: " .. tostring(reason) end
    return reason == nil, reason
end

-- IFile::OperateRange op 2 (filesystem.js:245-261).
function M.ipcFileInvalidate(S, fsHandle, path, size)
    local fileHandle = M.ipcOpenFile(S, fsHandle, path, 1)
    if fileHandle == 0 then return 0xFFFFFFFF end
    local pkt = mem.allocPage(0x2000)
    M.prepPacket(pkt, 4, 0x0E, {})
    mem.wr32(pkt + 0x10, M.SFCI)
    mem.wr32(pkt + 0x18, 5)
    mem.wr32(pkt + 0x20, 2)
    mem.wr64(pkt + 0x28, 0)
    mem.wr64(pkt + 0x30, size)
    S.send(fileHandle, pkt, 0x1000)
    local result = M.cmifReply(pkt).result
    S.close(fileHandle)
    return result
end

function M.ipcCreateDirectoryChecked(S, handle, path)
    return M._checkedPathCmd(S, handle, path, 2, 8)
end

function M.ipcCreateFileChecked(S, handle, path, size)
    local pathBuf = mem.allocPage(0x1000)
    local pkt = mem.allocPage(0x2000)
    mem.writeStr(pathBuf, path)
    M.prepPacket(pkt, 4 + 65536, 0x0C, {})
    M.writeXDesc(pkt, 8, pathBuf, #path + 1)
    mem.wr32(pkt + 0x10, M.SFCI)
    mem.wr32(pkt + 0x18, 0)
    mem.wr32(pkt + 0x20, 0)
    mem.wr32(pkt + 0x24, 0)
    mem.wr64(pkt + 0x28, size or 0)
    local transport = S.send(handle, pkt, 0x1000)
    return { transport = transport,
             result = transport == 0 and M.cmifReply(pkt).result or nil }
end

function M.ipcDeleteFileChecked(S, handle, path)
    return M._checkedPathCmd(S, handle, path, 1, 8)
end

function M._checkedPathCmd(S, handle, path, cmd, tag1)
    local pathBuf = mem.allocPage(0x1000)
    local pkt = mem.allocPage(0x2000)
    mem.writeStr(pathBuf, path)
    M.prepPacket(pkt, 4 + 65536, tag1, {})
    M.writeXDesc(pkt, 8, pathBuf, #path + 1)
    mem.wr32(pkt + 0x10, M.SFCI)
    mem.wr32(pkt + 0x18, cmd)
    local transport = S.send(handle, pkt, 0x1000)
    return { transport = transport,
             result = transport == 0 and M.cmifReply(pkt).result or nil }
end

-- RenameFile (filesystem.js:302-315).
function M.ipcRenameFileChecked(S, handle, oldPath, newPath)
    local oldBuf, newBuf = mem.allocPage(0x1000), mem.allocPage(0x1000)
    local pkt = mem.allocPage(0x2000)
    mem.writeStr(oldBuf, oldPath)
    mem.writeStr(newBuf, newPath)
    M.prepPacket(pkt, 4 + 131072, 8, {})
    M.writeXDesc(pkt, 8, oldBuf, #oldPath + 1, 0)
    M.writeXDesc(pkt, 16, newBuf, #newPath + 1, 1)
    mem.wr32(pkt + 0x20, M.SFCI)
    mem.wr32(pkt + 0x28, 5)
    local transport = S.send(handle, pkt, 0x1000)
    return { transport = transport,
             result = transport == 0 and M.cmifReply(pkt).result or nil }
end

function M.ipcGetFileSizeChecked(S, fileHandle)
    local pkt = mem.allocPage(0x2000)
    M.prepPacket(pkt, 4, 8, { {0x10, M.SFCI}, {0x18, 4} })
    local transport = S.send(fileHandle, pkt, 0x1000)
    if transport ~= 0 then return { transport = transport, result = nil, size = nil } end
    local reply = M.cmifReply(pkt)
    if reply.result ~= 0 then
        return { transport = transport, result = reply.result, size = nil }
    end
    local hi, lo = mem.rd64(pkt + reply.data)
    return { transport = transport, result = reply.result, size = { hi, lo } }
end

-- DeleteDirectoryRecursively (filesystem.js:424-435).
function M.ipcDeleteDirectoryRecursivelyChecked(S, handle, path)
    return M._checkedPathCmd(S, handle, path, 4, 8)
end

function M.ipcDeleteDirectoryRecursively(S, handle, path)
    local r = M.ipcDeleteDirectoryRecursivelyChecked(S, handle, path)
    if r.transport == 0 then return r.result end
    return 0xFFFFFFFF
end

-- Commit (filesystem.js:443-449).
function M.ipcCommitChecked(S, handle)
    local pkt = mem.allocPage(0x2000)
    M.prepPacket(pkt, 4, 8, { {0x10, M.SFCI}, {0x18, 10} })
    local transport = S.send(handle, pkt, 0x1000)
    if transport ~= 0 then return { transport = transport, result = nil } end
    return { transport = transport, result = M.cmifReply(pkt).result }
end

function M.ipcCommit(S, handle)
    local r = M.ipcCommitChecked(S, handle)
    if r.transport == 0 then return r.result end
    return 0xFFFFFFFF
end

-- OpenDirectory + ReadDirectory + close (filesystem.js:60-193).
function M.ipcListDirectory(S, handle, path, mode)
    mode = mode or 3
    local pathBuf = mem.allocPage(0x1000)
    mem.writeStr(pathBuf, path)
    local buf = mem.allocPage(0x2000)
    M.prepPacket(buf, 4 + 65536, 0x0C, {})
    M.writeXDesc(buf, 8, pathBuf, 0x301)
    mem.wr32(buf + 0x10, M.SFCI)
    mem.wr32(buf + 0x18, 9)
    mem.wr32(buf + 0x20, mode)
    S.send(handle, buf, 0x1000)
    local openReply = M.cmifReply(buf)
    if openReply.result ~= 0 or #openReply.moves == 0 then
        return { error = openReply.result ~= 0 and openReply.result or 0xFFFF,
                 entries = {} }
    end
    local dirHandle = openReply.moves[1]

    local ENTRY_SIZE, MAX_ENTRIES = 0x310, 64
    local outSize = ENTRY_SIZE * MAX_ENTRIES
    local outBuf = mem.allocPage(outSize + 0x1000)
    mem.fill(outBuf, 0, outSize)

    local readBuf = mem.allocPage(0x2000)
    mem.fill(readBuf, 0, 0x200)
    mem.wr32(readBuf, 4 + 16777216)
    mem.wr32(readBuf + 4, 8)
    mem.wr32(readBuf + 0x08, outSize)
    mem.wr32(readBuf + 0x0C, outBuf % 4294967296)
    mem.wr32(readBuf + 0x10, descWord2(outBuf, outSize, 0))
    mem.wr32(readBuf + 0x20, M.SFCI)
    mem.wr32(readBuf + 0x28, 0)  -- IDirectory::Read
    local readTransport = S.send(dirHandle, readBuf, 0x1000)

    local entries = {}
    local readError = readTransport
    if readTransport == 0 then
        local readReply = M.cmifReply(readBuf)
        if mem.rd32(readBuf + readReply.at) ~= M.SFCO then
            readError = 0xFFFFFFFF
        elseif readReply.result == 0 then
            local hi, lo = mem.rd64(readBuf + readReply.data)
            local count = math.min(hi * 4294967296 + lo, MAX_ENTRIES)
            for e = 0, count - 1 do
                local base = outBuf + e * ENTRY_SIZE
                local name = {}
                for c = 0, 0x300 do
                    local ch = mem.rd8(base + c)
                    if ch == 0 then break end
                    name[#name + 1] = string.char(ch)
                end
                entries[#entries + 1] = {
                    name = table.concat(name),
                    type = mem.rd8(base + 0x304),
                    size = mem.rd32(base + 0x30C) * 4294967296 + mem.rd32(base + 0x308) }
            end
            readError = 0
        else
            readError = readReply.result
        end
    end
    local closeResult = S.close(dirHandle)
    return { error = readError, entries = entries,
             directoryCloseResult = closeResult,
             readTransport = readTransport }
end

-- ipcGetEntryTypeRawBytes (util.mjs:348-377): encoding control.
function M.ipcGetEntryTypeRawBytes(S, handle, bytes)
    local pathBuf = mem.allocPage(0x1000)
    for i = 1, #bytes do mem.wr8(pathBuf + i - 1, bytes[i]) end
    local inputMatches = true
    for i = 1, #bytes do
        if mem.rd8(pathBuf + i - 1) ~= bytes[i] then inputMatches = false break end
    end
    local pkt = mem.allocPage(0x2000)
    M.prepPacket(pkt, 4 + 65536, 8, {})
    M.writeXDesc(pkt, 8, pathBuf, #bytes)
    mem.wr32(pkt + 0x10, M.SFCI)
    mem.wr32(pkt + 0x18, 7)
    local transport = S.send(handle, pkt, 0x1000)
    local typ = mem.rd32(pkt) % 65536
    local magic = mem.rd32(pkt + 0x10)
    if transport ~= 0 or typ ~= 0 or magic ~= M.SFCO then
        return { ok = false, transport = transport, type = typ, magic = magic,
                 result = 0xFFFFFFFF, canonical = 0xFFFFFFFF,
                 inputMatches = inputMatches }
    end
    local result = mem.rd32(pkt + 0x18)
    return { ok = true, transport = transport, type = typ, magic = magic,
             result = result, canonical = result % 0x3FFFFF,
             inputMatches = inputMatches }
end

-- checkAddressHeaderEncoding (util.mjs:381-395).
function M.checkAddressHeaderEncoding(S, headerBytes, savedHandle)
    local prefix = { 0x2F, 0x2E, 0x2E, 0x5C }
    local invalidBytes = { 0x2F, 0x2E, 0x2E, 0x5C, 0xFF, 0 }
    local encodedBytes = { 0x2F, 0x2E, 0x2E, 0x5C }
    for _, b in ipairs(headerBytes) do encodedBytes[#encodedBytes + 1] = b end
    encodedBytes[#encodedBytes + 1] = 0
    local invalid = M.ipcGetEntryTypeRawBytes(S, savedHandle, invalidBytes)
    local encoded = M.ipcGetEntryTypeRawBytes(S, savedHandle, encodedBytes)
    return { invalid = invalid, encoded = encoded,
             ok = invalid.ok and encoded.ok and invalid.inputMatches and
                  encoded.inputMatches and invalid.canonical == 0x2EEA02 and
                  encoded.canonical == 0x2EEC02 }
end

-- checkPathPairQuiet (wave.mjs:221-239).
function M.checkPathPairQuiet(S, savedHandle, path0, size0, path1, size1)
    local controlPkt = mem.allocPage(0x2000)
    local p0, p1 = mem.allocPage(0x1000), mem.allocPage(0x1000)
    mem.writeStr(p0, path0)
    mem.writeStr(p1, path1)
    M.prepPacket(controlPkt, 4 + 131072, 8, { {32, M.SFCI}, {40, 5} })
    M.writeXDesc(controlPkt, 8, p0, size0, 0)
    M.writeXDesc(controlPkt, 16, p1, size1, 1)
    local transport = S.send(savedHandle, controlPkt, 0x1000)
    local result = transport == 0 and M.cmifReply(controlPkt).result or 0xFFFFFFFF
    return { ok = transport == 0 and result == 0x202,
             transport = transport, result = result }
end

-- writeDirtyData (scratch.js:107-128).
function M.writeDirtyData(S, handle, dirtyFilePath, dirtyFileSize, writeBuf, writePkt)
    local writer = M.ipcOpenFile(S, handle, dirtyFilePath, 3)
    if writer == 0 then return false end
    M.prepPacket(writePkt, 4 + 1048576, 0x0E, {})
    mem.wr32(writePkt + 8, dirtyFileSize % 4294967296)
    mem.wr32(writePkt + 12, writeBuf % 4294967296)
    mem.wr32(writePkt + 16, descWord2(writeBuf, dirtyFileSize, 1))
    mem.wr32(writePkt + 0x20, M.SFCI)
    mem.wr32(writePkt + 0x28, 1)
    mem.wr32(writePkt + 0x30, 0)
    mem.wr64(writePkt + 0x38, 0)
    mem.wr64(writePkt + 0x40, dirtyFileSize)
    S.send(writer, writePkt, 0x1000)
    local result = M.cmifReply(writePkt).result
    S.close(writer)
    return result == 0
end

-- removeScratchTree (scratch.js:131-135).
function M.removeScratchTree(S, handle, scratchDir)
    return { remove = M.ipcDeleteDirectoryRecursively(S, handle, scratchDir),
             commit = M.ipcCommit(S, handle) }
end

-- normalizedPath (scratch.js:7-15).
function M.normalizedPath(prefix, length)
    local text = prefix
    local A16 = string.rep("A", 16)
    while #text < length do
        local remaining = length - #text
        if remaining == 1 then
            text = text .. "A"
        else
            local seg = math.min(32, remaining - 1)
            text = text .. "/" .. string.rep("A", seg)
        end
    end
    return text
end

-- applyCmifContext (orchestration.js:11-27): type 4 -> type 6 + token.
function M.applyCmifContext(pkt, ctx)
    local first = mem.rd32(pkt)
    local second = mem.rd32(pkt + 4)
    local at = 8
    if math.floor(second / 2147483648) ~= 0 then
        local special = mem.rd32(pkt + 8)
        at = at + 4 + ((special % 2 == 1) and 8 or 0)
        at = at + 4 * ((math.floor(special / 2) % 15) + (math.floor(special / 32) % 15))
    end
    at = at + (math.floor(first / 65536) % 15) * 8
    at = at + ((math.floor(first / 1048576) % 15) + (math.floor(first / 16777216) % 15)
        + (math.floor(first / 268435456) % 15)) * 12
    at = (at + 15) - ((at + 15) % 16)
    mem.wr32(pkt, (math.floor(first / 65536) * 65536 + 6) % 4294967296)
    mem.wr32(pkt + at + 4, 1)
    mem.wr32(pkt + at + 12, ctx)
end

return M
