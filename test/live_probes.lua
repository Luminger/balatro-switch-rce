-- Read-only native integration probes, sent into a disposable emulator VM.
-- Nothing here is packed in an archive. Each method is a separate RPC eval:
-- a failure identifies the offset family that was being exercised. No user
-- IDs, title file contents or host paths are returned to the runner.
local M = {}

---@return table launcher the main or RPC worker state
---@return table ffi raw LuaJIT ffi module
local function context()
    local launcher = assert(rawget(_G, "__LAUNCHER"), "launcher state absent")
    assert(launcher.info and launcher.info.off and launcher.info.sdk_base,
           "resolved native image absent")
    return launcher, assert(launcher.ffi, "raw ffi absent")
end

---@param why any
---@return table record an explicit failed probe, never a silent skip
local function failed(why)
    return {ok = false, available = true, reason = tostring(why)}
end

---@param why string
---@return table record an image-declared unavailable feature
local function absent(why)
    return {ok = true, available = false, reason = why}
end

-- Report the ONE image profile selected by main's present anchor and SDK
-- GOT/code identity. The worker inherits the same profile from main, rather
-- than attempting its own unrelated gadget-byte checks.
---@return table result selected profile and resolved module bases
function M.image()
    local launcher = context()
    local info = launcher.info
    if type(info.profile) ~= "string" or type(info.main_base) ~= "number" then
        return failed("resolved profile or main module base absent")
    end
    return {ok = true, available = true, profile = info.profile,
            main_resolved = true, sdk_resolved = true}
end

-- Invoke an actual SDK function using pointer args in separate scratch
-- allocations. A byte gate alone does not establish that a callable offset
-- has the right ABI; this also checks the returned pointer and copied bytes.
---@return table result copied byte count and status
function M.memcpy()
    local launcher, ffi = context()
    local info = launcher.info
    if not info.off.memcpy then return absent("image declares no memcpy") end
    local src, dst = ffi.new("uint8_t[16]"), ffi.new("uint8_t[16]")
    for i = 0, 15 do src[i] = i * 7 + 1; dst[i] = 0 end
    local fn = launcher.call.declare("void *",
        {"void *", "const void *", "size_t"}, info.sdk_base + info.off.memcpy)
    local result = fn(dst, src, 16)
    if tonumber(ffi.cast("uintptr_t", result)) ~= tonumber(ffi.cast("uintptr_t", dst)) then
        return failed("memcpy returned the wrong destination")
    end
    for i = 0, 15 do
        if tonumber(dst[i]) ~= tonumber(src[i]) then return failed("copy differed at byte " .. i) end
    end
    return {ok = true, available = true, bytes = 16}
end

-- Classify the ACTUAL mounted save, not the archive we built on the host.
-- This catches a wrong identity prefix or an emulator slot that booted an
-- old save while the RPC server happened to answer with similar code.
---@return table result build ID and savedata classification, no file contents
function M.savedata()
    local verdict, why = require("launcher.savedata").own()
    if not verdict then return failed(why) end
    if not verdict.exploit or (verdict.tracked_files or 0) < 40 then
        return failed("running save does not contain the full launcher")
    end
    return {ok = true, available = true, build = verdict.build_id,
            count = verdict.tracked_files}
end

-- Native wrappers and IPC: acquire a read-only account service session and
-- close the exact handle we own. No request is sent on the title's own save
-- mount and no game data is changed.
---@return table result owned handle was acquired and released
function M.service()
    local launcher, ffi = context()
    local module = require("launcher.service")
    local available, why = module.available(launcher.info)
    if not available then return absent(why) end
    local session
    session, why = module.open(ffi, launcher.call, launcher.info)
    if not session then return failed(why) end
    local handle
    handle, why = session.connect("acc:u0")
    if not handle then
        session.close_all()
        return failed(why)
    end
    local closed, close_why = session.close(handle)
    if not closed then
        session.close_all()
        return failed(close_why)
    end
    if #session.tracked() ~= 0 then return failed("owned handle still tracked") end
    return {ok = true, available = true, handles = 1}
end

-- This calls the account wrappers and checks their output canaries. It does
-- not return account identities or open another user's save.
---@return table result count only
function M.accounts()
    local launcher, ffi = context()
    local module = require("launcher.accounts")
    local available, why = module.available(launcher.info)
    if not available then return absent(why) end
    local users
    users, why = module.list(ffi, launcher.call, launcher.info)
    if not users then return failed(why) end
    return {ok = true, available = true, count = #users}
end

-- Split the account survey's IPC path into checkpoints so a hung service
-- call identifies its own stage rather than one opaque multi-call request.
---@return table result fsp-srv session acquired, initialized and closed
function M.account_fsp()
    local launcher, ffi = context()
    local module = require("launcher.accounts")
    local available, why = module.available(launcher.info)
    if not available then return absent(why) end
    local session
    session, why = require("launcher.service").open(ffi, launcher.call, launcher.info)
    if not session then return failed(why) end
    local root
    root, why = module.filesystem_service(session)
    if not root then
        session.close_all()
        return failed(why)
    end
    local closed, close_why = session.close(root)
    local released = session.close_all()
    if not closed or #released.failed > 0 then return failed(close_why or "fsp-srv handle leaked") end
    return {ok = true, available = true}
end

-- Control: query the harmless account count through a NEW acc:u0 session.
-- The SDK's cached wrapper already enumerated users; if this blocks after
-- one service session was closed, the issue predates GetProfile's payload.
---@return table result direct account count IPC succeeded
function M.account_count_ipc()
    local launcher, ffi = context()
    local available, why = require("launcher.accounts").available(launcher.info)
    if not available then return absent(why) end
    local session
    session, why = require("launcher.service").open(ffi, launcher.call, launcher.info)
    if not session then return failed(why) end
    local handle
    handle, why = session.connect("acc:u0")
    if not handle then return failed(why) end
    local reply
    reply, why = session.call(handle, 0)
    local released = session.close_all()
    if #released.failed > 0 then return failed("account-count handle did not close") end
    if not reply then return failed(why) end
    if reply.result ~= 0 then return failed("account-count request refused") end
    return {ok = true, available = true}
end

-- A one-off trace to identify which step of the deep profile request does
-- not return. Breadcrumbs stay in this run's disposable save only. The FTP
-- worker's filesystem lock is mandatory here: never race an unlocked write
-- with its service thread while observing a hang.
---@return table result handle and IPC stages completed
function M.account_profile_trace()
    local launcher, ffi = context()
    local module = require("launcher.accounts")
    local available, why = module.available(launcher.info)
    if not available then return absent(why) end
    local fs = launcher.locked_fs
    if not (fs and fs.write) then return failed("no guarded filesystem for deep trace") end
    ---@param stage string stage to store without IDs or user data
    ---@return nil
    local function stage(stage)
        local ok, reason = fs.write("launcher_account_probe_stage.txt", stage)
        assert(ok, tostring(reason))
    end
    stage("list-start")
    local users
    users, why = module.list(ffi, launcher.call, launcher.info)
    if not users or #users == 0 then return failed(why or "no user") end
    stage("session-start")
    local session
    session, why = require("launcher.service").open(ffi, launcher.call, launcher.info)
    if not session then return failed(why) end
    stage("connect-start")
    local account
    account, why = session.connect("acc:u0")
    if not account then return failed(why) end
    stage("request-start")
    local original_send = session.send_sync
    ---@param ... any native send arguments
    ---@return any result
    session.send_sync = function(...)
        stage("transport-enter")
        local result = original_send(...)
        stage("transport-return")
        return result
    end
    local reply
    reply, why = session.call(account, 5, users[1].raw)
    stage("request-returned")
    local released = session.close_all()
    stage("handles-closed")
    if #released.failed > 0 then return failed("handle close failed") end
    if not reply then return failed(why) end
    if reply.result ~= 0 or #reply.moves ~= 1 then
        return failed("profile refused or no handle")
    end
    return {ok = true, available = true}
end

---@return table result account's read-only profile handle opens and closes
function M.account_profile_open()
    local launcher, ffi = context()
    local module = require("launcher.accounts")
    local available, why = module.available(launcher.info)
    if not available then return absent(why) end
    local users
    users, why = module.list(ffi, launcher.call, launcher.info)
    if not users then return failed(why) end
    if #users == 0 then return failed("no provisioned account to query") end
    local session
    session, why = require("launcher.service").open(ffi, launcher.call, launcher.info)
    if not session then return failed(why) end
    local account
    account, why = session.connect("acc:u0")
    if not account then return failed(why) end
    local reply
    reply, why = session.call(account, 5, users[1].raw)
    local released = session.close_all()
    if #released.failed > 0 then return failed("profile open left owned handles") end
    if not reply then return failed(why) end
    if reply.result ~= 0 or #reply.moves ~= 1 then
        return failed("profile open refused or did not return one handle")
    end
    return {ok = true, available = true}
end

---@return table result first nickname read without returning its private bytes
function M.account_nickname()
    local launcher, ffi = context()
    local module = require("launcher.accounts")
    local available, why = module.available(launcher.info)
    if not available then return absent(why) end
    local users
    users, why = module.list(ffi, launcher.call, launcher.info)
    if not users then return failed(why) end
    if #users == 0 then return failed("no provisioned account to query") end
    local session
    session, why = require("launcher.service").open(ffi, launcher.call, launcher.info)
    if not session then return failed(why) end
    local nickname
    nickname, why = module.nickname(session, users[1].raw)
    local released = session.close_all()
    if #released.failed > 0 then return failed("nickname query leaked an owned handle") end
    if not nickname then return failed(why) end
    return {ok = true, available = true}
end

-- Exercise read-only account IPC, nickname and save-size queries. Every
-- owned session is closed; unknown outcomes do not become a pass. Neither
-- UIDs nor nicknames leave the VM.
---@return table result surveyed account count
function M.account_survey()
    local launcher, ffi = context()
    local accounts = require("launcher.accounts")
    local available, why = accounts.available(launcher.info)
    if not available then return absent(why) end
    local session
    session, why = require("launcher.service").open(ffi, launcher.call, launcher.info)
    if not session then return failed(why) end
    local records
    records, why = accounts.survey(ffi, launcher.call, launcher.info, session, false)
    local released = session.close_all()
    if #released.failed > 0 then return failed("account survey left owned handles") end
    if not records then return failed(why) end
    for _, record in ipairs(records) do
        if not record.save or record.save.state == "uncertain" then
            return failed("account save could not be classified")
        end
    end
    return {ok = true, available = true, count = #records}
end

-- Walk the already-mounted title save list, without opening or closing any
-- filesystem session. A wrong mount sentinel is reported as a mismatch.
---@return table result mount count and save presence
function M.mounts()
    local launcher, ffi = context()
    local module = require("launcher.mounts")
    local available, why = module.available(launcher.info)
    if not available then return absent(why) end
    local entries
    entries, why = module.list(ffi, launcher.info)
    if not entries then return failed(why) end
    for _, entry in ipairs(entries) do
        if entry.name == "save" then
            return {ok = true, available = true, count = #entries}
        end
    end
    return failed("running title's save mount not found")
end

-- Resolve the selected image's native-frame constructor, but do NOT run
-- a native frame thread here. The exact-SDK offline replay tests do that
-- separately; this probe reports profile-driven construction only.
---@return table result for this image's frame feature
function M.frames()
    local launcher, ffi = context()
    local backend, why = require("launcher.frames").for_image(ffi, launcher.info)
    if not backend then
        local off = launcher.info.off
        if not (off.frame_call4 or off.frame_ctx_loader or off.frame_capture64) then
            return absent(why)
        end
        return failed(why)
    end
    return {ok = true, available = true, backend = backend.mode, executed = false}
end

-- EXECUTE the native-thread example: spawn a couple of raw kernel threads,
-- each running a frame of SDK calls with no interpreter, join them and
-- verify. Unlike the frames probe, this actually RUNS native threads.
---@return table result for this image's native-thread feature
function M.threads()
    local launcher, ffi = context()
    local demo = require("launcher.thread_demo")
    local available, why = demo.available(ffi, launcher.info)
    if not available then return absent(why) end
    local result, run_why = demo.run(ffi, launcher.call, launcher.info)
    if not result then return failed(run_why) end
    if not result.copied then return failed("a thread's native calls did not take effect") end
    return {ok = true, available = true, count = result.threads, executed = true,
            calls = result.calls}
end

-- Bind the exact SVC stubs and memory barrier without issuing a wait, signal
-- or other kernel operation from the main VM. Actual worker transport is
-- independently covered by the worker-hosted RPC/FTP round-trips.
---@return table result for this image's ordering primitives
function M.sync()
    local launcher, ffi = context()
    local info = launcher.info
    if not (info.off.svc_wait and info.off.svc_signal and info.off.barrier) then
        return absent("this image has no recovered cross-thread primitives")
    end
    local bound, why = require("launcher.sync").bind(ffi, launcher.call, info)
    if not bound then return failed(why) end
    return {ok = true, available = true, barrier_offset = bound.barrier_offset}
end

return M
