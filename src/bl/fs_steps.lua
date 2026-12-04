-- fs_steps.lua — port of CivSwitchFS src/core/steps/{setup,campaign,alias,
-- discovery,cleanup}.mjs (the S-step pipeline). Coordinates the modules;
-- every stage keeps its CivSwitch failure reason strings.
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
local promotion = require("bl.fs_promotion")

local CP, RL = planmod.CP, planmod.RL
local M = { SCRATCH_DIR = "/hole", NOT_FOUND = 0x202 }
M.USER_CONFIG_PATH = "bl_fs_user.hex"

local function failed(reason, detail)
    return { ok = false, failureReason = reason,
             detail = detail and tostring(detail) or nil }
end

-- ── S1: borrow scheduling ──────────────────────────────────────────────────

function M.borrowRawThreadScheduling(S)
    local rawScheduling, why = threads.borrowThreadScheduling(S)
    if not rawScheduling then
        return failed("raw-thread-scheduling-unavailable", why)
    end
    if rawScheduling.priority + 12 > 63 then
        return failed("priority-range-too-narrow",
            ("base=%d; need=13"):format(rawScheduling.priority))
    end
    return { ok = true, rawScheduling = rawScheduling }
end

-- ── S2: sessions ───────────────────────────────────────────────────────────

function M.openFspSessions(S)
    local owned = { root = 0, save = 0, saved = 0, temporary = 0 }
    local ok, result = pcall(function()
        owned.root = ipc.openFspSession(S)
        if owned.root == 0 then return failed("fsp-session-open-failed") end
        local pktBuf = mem.allocPage(0x2000)

        -- Both clones refer to Balatro's own Account save. Track every
        -- handle before a later IPC or allocation can fail.
        local why, rejectedHandle
        owned.save, why, rejectedHandle = M.openSaveDataFileSystem(S, owned.root)
        if owned.save == 0 then
            owned.save = rejectedHandle or 0
            return failed("save-mount-unavailable", why)
        end
        owned.saved = ipc.cloneFsSession(S, owned.save)
        if owned.saved == 0 then return failed("save-filesystem-clone-failed") end
        owned.temporary = ipc.cloneFsSession(S, owned.save)
        if owned.temporary == 0 then
            return failed("temporary-filesystem-clone-failed")
        end
        local closeRc = S.close(owned.save) % 4294967296
        if closeRc ~= 0 then
            return failed("save-handle-close-failed", mem.hex32(closeRc))
        end
        owned.save = 0
        return { ok = true, pktBuf = pktBuf,
                 handles = { rootSession = owned.root,
                             savedHandle = owned.saved,
                             temporaryHandle = owned.temporary } }
    end)
    if ok and result.ok then return result end
    local errors = {}
    for _, name in ipairs({ "temporary", "saved", "save", "root" }) do
        local h = owned[name]
        if h ~= 0 then
            local didClose, rc = pcall(S.close, h)
            if not didClose or rc % 4294967296 ~= 0 then
                errors[#errors + 1] = name .. "=" .. tostring(rc)
            end
        end
    end
    local reason = ok and result.failureReason or "fsp-session-setup-exception"
    local detail = ok and result.detail or tostring(result)
    if #errors > 0 then detail = tostring(detail) .. " close=" .. table.concat(errors, ",") end
    local outcome = failed(reason, detail)
    outcome.rollbackVerified = #errors == 0
    return outcome
end

-- Open the game's OWN save filesystem. CivSwitch located the loader's
-- already-mounted "save" by walking the Civ7 SDK's mount table
-- (ipc/mount.js:7-22, class-(c) offset F_FindMount — Civ7-specific). The
-- Balatro sdk's mount registry is a hash-map variant. This port uses cmd 51
-- with current application id, Account type and an EXPLICIT selected user's
-- 16-byte UID. Zero UID means common save in FsSaveDataAttribute, not the
-- selected account save. A private ZIP preparation step places the UID in
-- bl_fs_user.hex; absent/invalid config stops before any save write. After
-- cmd 51, the opened filesystem must contain that same config marker.
function M.configuredUserUid()
    local data = love and love.filesystem and
                 love.filesystem.read(M.USER_CONFIG_PATH)
    if type(data) ~= "string" then return nil, "missing user UID config" end
    local hex = data:gsub("%s+", "")
    if #hex ~= 32 or hex:find("[^0-9a-fA-F]") then
        return nil, "invalid user UID config"
    end
    local uid, nonzero = {}, false
    for i = 1, 32, 2 do
        local b = tonumber(hex:sub(i, i + 1), 16)
        uid[#uid + 1] = b
        if b ~= 0 then nonzero = true end
    end
    if not nonzero then return nil, "common/zero UID refused" end
    return uid
end

function M.openSaveDataFileSystem(S, rootSession)
    local uid, why = M.configuredUserUid()
    if not uid then return 0, why end
    local pkt = mem.allocPage(0x2000)
    -- libounce fsOpenSaveDataFileSystem sends an IN-RAW struct:
    -- {u8 space, pad[7], FsSaveDataAttribute attr[0x40]}. No X descriptor.
    -- The HIPC raw-word count is 8 CMIF words + 0x48/4 input words.
    ipc.prepPacket(pkt, 4, 26, {})
    mem.wr32(pkt + 0x10, ipc.SFCI)
    mem.wr32(pkt + 0x18, 51)      -- OpenSaveDataFileSystem
    mem.wr32(pkt + 0x20, 1)       -- SaveDataSpaceId_User, zero pad
    -- attr begins at +0x28; application_id=0 means current title. UID is
    -- at attr+8 and Account save type at attr+0x20.
    for i = 1, 16 do mem.wr8(pkt + 0x30 + i - 1, uid[i]) end
    mem.wr8(pkt + 0x48, 1)        -- FsSaveDataType_Account
    local transport = S.send(rootSession, pkt, 0x1000)
    if transport ~= 0 then return 0, "save open transport " .. mem.hex32(transport) end
    local reply = ipc.cmifReply(pkt)
    if reply.result ~= 0 or #reply.moves == 0 then
        for _, h in ipairs(reply.moves) do S.close(h) end
        return 0, "save open result " .. mem.hex32(reply.result)
    end
    local handle = reply.moves[1]
    -- LÖVE's virtual save root is the physical `.lovegame` directory; cmd51
    -- sees the account-save filesystem above it.
    local hex = {}
    for i = 1, 16 do hex[#hex + 1] = ("%02x"):format(uid[i]) end
    local exact = table.concat(hex) .. "\n"
    local markerOk, markerWhy = ipc.ipcReadSmallFileExact(S, handle,
        "/.lovegame/" .. M.USER_CONFIG_PATH, exact)
    if not markerOk then
        return 0, "opened save marker mismatch: " .. tostring(markerWhy),
               handle
    end
    return handle
end

-- ── S3: scratch tree (setup.mjs:111-262) ──────────────────────────────────

function M.createScratchTree(S, st)
    local config = st.config
    local savedHandle, temporaryHandle = st.savedHandle, st.temporaryHandle
    local SCRATCH_DIR = M.SCRATCH_DIR
    local dirtyFilePath = SCRATCH_DIR .. "/commit_data"
    local canaryPath = ipc.normalizedPath(SCRATCH_DIR .. "/canary",
                                          config.CANARY_LENGTH)
    local selectedDir = SCRATCH_DIR .. "/selected"
    local segmentSalt = tostring(math.floor(tonumber(S.tick()) % 2 ^ 41))
    local segments = { "S0_" .. segmentSalt, "S1_" .. segmentSalt,
                       "S2_" .. segmentSalt }
    local markerPath = table.concat({ SCRATCH_DIR, segments[1], segments[2],
        segments[3], "SPAN_MARKER" }, "/")

    local scratchBefore = ipc.ipcGetEntryType(S, savedHandle, SCRATCH_DIR)
    if scratchBefore.error ~= 0x202 then
        return failed("scratch-path-must-be-absent",
            "result=" .. mem.hex32(scratchBefore.error))
    end
    local spaceBefore = ipc.ipcFreeSpace(S, savedHandle, "/")
    if spaceBefore.error ~= 0 or
       spaceBefore.bytes <= config.DIRTY_FILE_SIZE + 0x500000 then
        return failed("insufficient-save-free-space")
    end

    local rootRc = ipc.ipcCreateDirectory(S, savedHandle, SCRATCH_DIR)
    local commitRc = rootRc == 0 and ipc.ipcCommit(S, savedHandle) or nil
    if rootRc ~= 0 or commitRc ~= 0 then
        ipc.removeScratchTree(S, savedHandle, SCRATCH_DIR)
        return failed("scratch-root-create-or-commit-failed")
    end
    if ipc.ipcCreateFile(S, savedHandle, dirtyFilePath,
                         config.DIRTY_FILE_SIZE) ~= 0 then
        ipc.removeScratchTree(S, savedHandle, SCRATCH_DIR)
        return failed("dirty-file-create-failed")
    end

    -- Canary chain of nested directories.
    local parts = {}
    for seg in canaryPath:sub(2):gmatch("[^/]+") do parts[#parts + 1] = seg end
    for i = 3, #parts do
        local path = "/" .. table.concat(parts, "/", 1, i - 1)
        local rc = ipc.ipcCreateDirectory(S, savedHandle, path)
        if rc ~= 0 and (rc % 0x3FFFFF) ~= 0x402 then
            ipc.removeScratchTree(S, savedHandle, SCRATCH_DIR)
            return failed("canary-chain-create-failed",
                ("index=%d result=%s"):format(i, mem.hex32(rc)))
        end
    end
    if ipc.ipcCreateFile(S, savedHandle, canaryPath, 1) ~= 0 then
        ipc.removeScratchTree(S, savedHandle, SCRATCH_DIR)
        return failed("canary-chain-create-failed", "final file create")
    end

    -- Empty-path abort control.
    local setupPkt = mem.allocPage(0x2000)
    local setupPath = mem.allocPage(0x1000)
    mem.wr8(setupPath, 0)
    ipc.prepPacket(setupPkt, 4 + 65536, 8, {})
    ipc.writeXDesc(setupPkt, 8, setupPath, 1)
    mem.wr32(setupPkt + 0x10, ipc.SFCI)
    mem.wr32(setupPkt + 0x18, 7)
    local abortTransport = S.send(savedHandle, setupPkt, 0x1000)
    if abortTransport ~= 0 then
        ipc.removeScratchTree(S, savedHandle, SCRATCH_DIR)
        return failed("abort-control-transport-failed",
            mem.hex32(abortTransport))
    end
    local abortControlCanonical = ipc.cmifReply(setupPkt).result % 0x3FFFFF

    if ipc.ipcCreateDirectory(S, savedHandle, selectedDir) ~= 0 then
        ipc.removeScratchTree(S, savedHandle, SCRATCH_DIR)
        return failed("selected-directory-create-failed")
    end
    local running = SCRATCH_DIR
    for _, seg in ipairs(segments) do
        running = running .. "/" .. seg
        if ipc.ipcCreateDirectory(S, temporaryHandle, running) ~= 0 then
            ipc.removeScratchTree(S, savedHandle, SCRATCH_DIR)
            return failed("span-directory-create-failed")
        end
    end
    if ipc.ipcCreateFile(S, temporaryHandle, markerPath, 1) ~= 0 then
        ipc.removeScratchTree(S, savedHandle, SCRATCH_DIR)
        return failed("span-marker-create-failed")
    end
    if ipc.ipcCommit(S, savedHandle) ~= 0 then
        ipc.removeScratchTree(S, savedHandle, SCRATCH_DIR)
        return failed("scratch-tree-commit-failed")
    end

    return { ok = true, SCRATCH_DIR = SCRATCH_DIR,
             abortControlCanonical = abortControlCanonical,
             canaryPath = canaryPath, dirtyFilePath = dirtyFilePath,
             segments = segments, selectedDir = selectedDir,
             setupPath = setupPath, setupPkt = setupPkt }
end

-- ── S4-S10: storage/clones/packets/wave infrastructure ────────────────────

function M.prepareInfrastructure(S, st)
    local config = st.config
    local rootSession = st.rootSession
    local storageHandle, auxiliaryStorageHandle = 0, 0
    local saveClones, rootClones = {}, {}
    local triggerHandle, extentTriggerHandle = 0, 0
    local function rollback(reason, detail)
        local errors = {}
        local function close(h, name)
            if not h or h == 0 then return end
            local ok, rc = pcall(S.close, h)
            if not ok or rc % 4294967296 ~= 0 then
                errors[#errors + 1] = name .. "=" .. tostring(rc)
            end
        end
        close(auxiliaryStorageHandle, "aux-storage")
        close(extentTriggerHandle, "extent-trigger")
        close(triggerHandle, "trigger")
        for i, h in ipairs(rootClones) do close(h, "root-clone-" .. i) end
        for i, h in ipairs(saveClones) do close(h, "save-clone-" .. i) end
        close(storageHandle, "storage")
        local outcome = failed(reason, detail)
        outcome.rollbackVerified = #errors == 0
        if #errors > 0 then
            outcome.detail = tostring(outcome.detail or "") ..
                " rollback=" .. table.concat(errors, ",")
        end
        return outcome
    end

    local ok, result = pcall(function()

    -- S4: primary IStorage + clones.
    storageHandle = ipc.openContentStorage(S, rootSession)
    if storageHandle == 0 then return failed("primary-storage-open-failed") end
    for i = 1, 6 do
        local h = ipc.cloneFsSession(S, st.savedHandle)
        if h == 0 then return failed("save-filesystem-clone-failed") end
        saveClones[i] = h
    end
    for i = 1, 4 do
        local h = ipc.cloneFsSession(S, rootSession)
        if h == 0 then return failed("root-filesystem-clone-failed") end
        rootClones[i] = h
    end

    -- S5: trigger handles.
    triggerHandle = ipc.cloneFsSession(S, st.savedHandle)
    extentTriggerHandle = ipc.cloneFsSession(S, st.temporaryHandle)
    if triggerHandle == 0 or extentTriggerHandle == 0 then
        return failed("trigger-handle-clone-failed")
    end

    -- S6: packet buffers.
    local extentTotal = config.EXTENT_SIZE + 1
    local triggerBuf = mem.allocPage(0x2000)
    local fragmentBufs = {}
    for i = 1, 4 do fragmentBufs[i] = mem.allocPage(0x2000) end
    local canaryBufMem = mem.allocPage(0x1000)
    mem.writeStr(canaryBufMem, st.canaryPath)
    local guardPath = ipc.normalizedPath(M.SCRATCH_DIR .. "/absent", 0x300)
    local guardPathC = guardPath:sub(1, -2) .. "C"
    local guardBuf0, guardBuf1 = mem.allocPage(0x1000), mem.allocPage(0x1000)
    mem.writeStr(guardBuf0, guardPath)
    mem.writeStr(guardBuf1, guardPathC)
    local fillerSrc = "/NS2_SRC00000000"
    local fillerDst = ipc.normalizedPath(M.SCRATCH_DIR .. "/page_absent", 0x7EF)
    local fillerBuf0, fillerBuf1 = mem.allocPage(0x1000), mem.allocPage(0x1000)
    mem.writeStr(fillerBuf0, fillerSrc)
    mem.writeStr(fillerBuf1, fillerDst)

    -- S7: request packets (setup.mjs:389-459).
    local REQ = {}
    for i = 1, 13 do REQ[i] = mem.allocPage(0x2000) end
    ipc.prepPacket(REQ[1], 4, 8, { {16, ipc.SFCI}, {24, 10} })  -- Commit

    local bottleneckRecv = mem.allocPage(config.WAVE_READ_SIZE + 0x2000)
    ipc.prepPacket(REQ[2], 4 + 16777216, 0x0C, {})
    mem.wr32(REQ[2] + 8, config.WAVE_READ_SIZE)
    mem.wr32(REQ[2] + 12, bottleneckRecv % 4294967296)
    mem.wr32(REQ[2] + 16, ipc.descWord2(bottleneckRecv, config.WAVE_READ_SIZE, 1))
    mem.wr32(REQ[2] + 0x20, ipc.SFCI)
    mem.wr32(REQ[2] + 0x28, 0)
    mem.wr64(REQ[2] + 0x30, 0)
    mem.wr64(REQ[2] + 0x38, config.WAVE_READ_SIZE)

    for i = 0, 3 do  -- roles 2-5: cmd 1002 fragments
        ipc.prepPacket(REQ[3 + i], 4 + 65536, 8,
            { {16, ipc.SFCI}, {24, 1002} })
        ipc.writeXDesc(REQ[3 + i], 8, fragmentBufs[i + 1], config.SLOT_SIZE)
    end
    ipc.prepPacket(REQ[7], 4 + 65536, 8, { {16, ipc.SFCI}, {24, 7} })
    ipc.writeXDesc(REQ[7], 8, canaryBufMem, #st.canaryPath + 1)

    for idx = 8, 9 do  -- roles 7-8 fillers (built though inactive)
        ipc.prepPacket(REQ[idx], 4 + 131072, 8,
            { {32, ipc.SFCI}, {40, 5} })
        ipc.writeXDesc(REQ[idx], 8, fillerBuf0, 16)
        ipc.writeXDesc(REQ[idx], 16, fillerBuf1, 0x7F0, 1)
    end

    local pinPkt, clearPkt, prePkt = mem.allocPage(0x2000),
        mem.allocPage(0x2000), mem.allocPage(0x2000)
    ipc.prepPacket(pinPkt, 4, 8, { {16, ipc.SFCI}, {24, 200} })
    mem.wr32(pinPkt, 6) mem.wr32(pinPkt + 20, 1) mem.wr32(pinPkt + 28, 9)
    ipc.prepPacket(clearPkt, 4, 8, { {16, ipc.SFCI}, {24, 1009} })
    mem.wr32(clearPkt, 6) mem.wr32(clearPkt + 20, 1) mem.wr32(clearPkt + 28, 9)
    ipc.prepPacket(prePkt, 4, 8, { {16, ipc.SFCI}, {24, 1009} })
    mem.wr32(prePkt, 6) mem.wr32(prePkt + 20, 1) mem.wr32(prePkt + 28, 9)

    ipc.prepPacket(REQ[10], 4, 8, {})  -- role 9: CloseObject placeholder
    mem.wr8(REQ[10] + 16, 2)
    mem.wr32(REQ[10] + 20, 0)
    mem.wr32(REQ[10] + 28, 0)

    for idx = 11, 12 do  -- roles 10-11 guards
        ipc.prepPacket(REQ[idx], 4 + 131072, 8,
            { {32, ipc.SFCI}, {40, 5} })
        ipc.writeXDesc(REQ[idx], 8, guardBuf0, 0x301)
        ipc.writeXDesc(REQ[idx], 16, guardBuf1, 0x301, 1)
    end
    ipc.prepPacket(REQ[13], 4 + 65536, 8, { {16, ipc.SFCI}, {24, 7} })
    ipc.writeXDesc(REQ[13], 8, triggerBuf, config.SLOT_SIZE)

    -- S8: path-pair control (guards active, fillers not).
    local fillersActive = false
    for _, r in ipairs(config.workerRoles) do
        if r == 7 or r == 8 then fillersActive = true end
    end
    if fillersActive then
        local fc = ipc.checkPathPairQuiet(S, st.savedHandle, fillerSrc, 16,
                                          fillerDst, 0x7F0)
        if not fc.ok then return failed("path-pair-control-failed") end
    end
    local gc = ipc.checkPathPairQuiet(S, st.savedHandle, guardPath, 0x301,
                                      guardPathC, 0x301)
    if not gc.ok then return failed("path-pair-control-failed") end
    auxiliaryStorageHandle = ipc.openContentStorage(S, rootSession)
    if auxiliaryStorageHandle == 0 then
        return failed("auxiliary-storage-open-failed")
    end

    -- S9: CMIF contexts.
    for i = 1, 13 do
        if i ~= 10 then
            local ctx = (i == 1 or (i >= 3 and i <= 6)) and 3 or 9
            ipc.applyCmifContext(REQ[i], ctx)
        end
    end
    ipc.applyCmifContext(pinPkt, 9)
    ipc.applyCmifContext(clearPkt, 9)
    ipc.applyCmifContext(prePkt, 9)

    -- S10: wave infrastructure.
    local roleHandles = { saveClones[1], storageHandle, rootClones[1],
        rootClones[2], rootClones[3], rootClones[4], saveClones[2],
        saveClones[3], saveClones[4], 0, saveClones[5], saveClones[6],
        triggerHandle }
    local gates = wave.createGateBlock()
    if st.G then st.G.valuePool = gates.valuePool end
    local plans = wave.buildPlans({ config = config, REQ = REQ,
        clearPkt = clearPkt, gates = gates, pinPkt = pinPkt, prePkt = prePkt,
        roleHandles = roleHandles, rootSession = rootSession,
        triggerBuf = triggerBuf })
    local sendIndices = {}
    for i = 1, 13 do sendIndices[i] = wave.findLastSendIndex(plans[i]) end
    local pinSendIndex = wave.findSendForPacket(plans[10], pinPkt)
    local clearSendIndex = wave.findSendForPacket(plans[10], clearPkt)
    local preSendIndex = wave.findSendForPacket(plans[10], prePkt)

    local G = st.G
    local waveData = wave.buildWaveFrames(plans, REQ, triggerBuf, G)
    local workerResources = threads.allocWorkerResources(13)

    local function bkp(pkt)
        local b = mem.allocPage(0x2000)
        mem.copy(b, pkt, 0x1000)
        return { pkt = pkt, backup = b }
    end
    local waveExtra = { packets = { bkp(pinPkt), bkp(clearPkt), bkp(prePkt) },
                        triggerBuf = triggerBuf, triggerFirstByte = 0x2F }

    return { ok = true, storageHandle = storageHandle, saveClones = saveClones,
             rootClones = rootClones, triggerHandle = triggerHandle,
             extentTriggerHandle = extentTriggerHandle,
             auxiliaryStorageHandle = auxiliaryStorageHandle,
             REQ = REQ, pinPkt = pinPkt, clearPkt = clearPkt, prePkt = prePkt,
             gates = gates, sendIndices = sendIndices,
             pinSendIndex = pinSendIndex, clearSendIndex = clearSendIndex,
             preSendIndex = preSendIndex, waveData = waveData,
             workerResources = workerResources, waveExtra = waveExtra,
             triggerBuf = triggerBuf, fragmentBufs = fragmentBufs,
             extentTotal = extentTotal }
    end)
    if ok and result.ok then return result end
    return rollback(ok and result.failureReason or "infrastructure-exception",
        ok and result.detail or tostring(result))
end

return M
