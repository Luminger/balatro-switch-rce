-- Who is on this console, and what this title's save looks like for each of
-- them.
--
-- Users come from the SDK's own nn::account wrappers rather than from
-- hand-rolled account IPC: ListAllUsers writes its answer through an output
-- buffer descriptor that the wrapper builds itself, so calling the wrapper
-- is both shorter and the only form that has ever been exercised on this
-- image. Nicknames and save sizes have no such wrapper at a known address,
-- so those go over the service transport directly.
--
-- EVERYTHING HERE IS READ-ONLY. No save is created, mounted for writing,
-- written, deleted or committed. The one handle each query opens is closed
-- again by the same call that opened it.
--
-- The save belonging to the user the title is RUNNING AS cannot be opened a
-- second time: the running mount holds it, and the attempt comes back
-- TargetLocked. That refusal is not an error to work around - it is how the
-- survey identifies which account is playing.
local bytes = require("launcher.bytes")
local offsets = require("launcher.offsets")
local filesystem = require("launcher.filesystem")
local service = require("launcher.service")

local M = {}

M.OFFSET_KEYS = { "account_user_count", "account_list_users" }

-- nn::account refuses more than eight users per console, and the output
-- buffer is sized from that bound rather than from the reported count.
M.MAX_USERS = 8
local UID_BYTES, CANARY = 16, 0xa5

-- acc:u0 commands.
local GET_PROFILE = 5
-- nn::account::IProfile commands.
local PROFILE_GET_BASE = 1
-- AccountProfileBase: uid[16], last_edited(u64), nickname[0x20].
local PROFILE_BASE_SIZE, NICKNAME_AT, NICKNAME_SIZE = 0x38, 25, 0x20

-- fsp-srv commands.
local SET_CURRENT_PROCESS = 1
local OPEN_SAVE_DATA_FILESYSTEM = 51
-- nn::fs::IFileSystem commands.
local GET_FREE_SPACE, GET_TOTAL_SPACE = 11, 12

-- fsp-srv reports a save held by a live mount as TargetLocked.
local TARGET_LOCKED = 0xe02

---@param info launcher.resolve.image? resolved image; a missing image is answered, not asserted
---@return boolean ok
---@return string? reason
function M.available(info)
    for _, key in ipairs(M.OFFSET_KEYS) do
        if not (info and info.off and info.off[key]) then
            return false, ("this image declares no %s offset"):format(key)
        end
    end
    return true
end

-- Every user on the console, as {uid = <32 hex chars>, raw = <16 bytes>}.
--
-- The output buffer is bracketed by canaries and checked afterwards: this
-- is a native call writing into our memory from a count we did not choose,
-- so "the SDK wrote exactly where it said it would" is verified rather than
-- assumed. A mismatch between the counted and listed totals, a zero UID or
-- a duplicate are all treated as "do not trust this list".
---@param ffi table
---@param call table native-call surface with declare()
---@param info launcher.resolve.image
---@return table[]? users {uid = <32 hex chars>, raw = <16 bytes>}
---@return string? reason
function M.list(ffi, call, info)
    assert(ffi and call and info and info.sdk_base, "accounts.list needs ffi, call and info")
    local ok, why = M.available(info)
    if not ok then return nil, why end

    local gated, gate_why = offsets.verify_all(ffi, info, M.OFFSET_KEYS)
    if not gated then return nil, gate_why end

    local count_out = ffi.new("uint32_t[1]")
    count_out[0] = 0xffffffff
    local counted = call.declare("uint32_t", {"void *"},
        info.sdk_base + info.off.account_user_count)(count_out)
    if counted == nil then return nil, "user count uncertain (not replayed)" end
    local count_result = tonumber(counted)
    if count_result == nil then return nil, "user count returned no Result" end
    if count_result ~= 0 then
        return nil, "user count refused: " .. service.describe_result(count_result)
    end
    local count = tonumber(count_out[0])
    if count == nil then return nil, "user count is unreadable" end
    if count < 0 or count > M.MAX_USERS then
        return nil, ("implausible user count %d"):format(count)
    end

    local span = M.MAX_USERS * UID_BYTES
    local backing = ffi.new("uint8_t[?]", span + 2 * UID_BYTES)
    ffi.fill(backing, span + 2 * UID_BYTES, 0)
    ffi.fill(backing, UID_BYTES, CANARY)
    ffi.fill(backing + UID_BYTES + span, UID_BYTES, CANARY)

    local listed_out = ffi.new("uint32_t[1]")
    listed_out[0] = 0xffffffff
    local listed = call.declare("uint32_t", {"void *", "void *", "int32_t"},
        info.sdk_base + info.off.account_list_users)(
            listed_out, backing + UID_BYTES, M.MAX_USERS)
    if listed == nil then return nil, "user list uncertain (not replayed)" end
    local list_result = tonumber(listed)
    if list_result == nil then return nil, "user list returned no Result" end
    if list_result ~= 0 then
        return nil, "user list refused: " .. service.describe_result(list_result)
    end
    for i = 0, UID_BYTES - 1 do
        if backing[i] ~= CANARY or backing[UID_BYTES + span + i] ~= CANARY then
            return nil, "user list wrote outside its buffer"
        end
    end

    local got = tonumber(listed_out[0])
    if got == nil then return nil, "user list reported no count" end
    if got ~= count then
        return nil, ("user count disagrees with the list: %d then %d"):format(count, got)
    end

    local users, seen = {}, {}
    for i = 0, got - 1 do
        local raw = ffi.string(backing + UID_BYTES + i * UID_BYTES, UID_BYTES)
        if raw == string.rep("\0", UID_BYTES) then
            return nil, "user list contains a zero UID"
        end
        local id = bytes.hex(raw)
        if seen[id] then return nil, "user list contains a duplicate UID" end
        seen[id] = true
        users[#users + 1] = {uid = id, raw = raw}
    end
    return users
end

-- The nickname for one UID, over acc:u0. Opens an IProfile, reads its base
-- record, closes it.
---@param session table service session
---@param uid_raw string 16 bytes
---@return string? nickname
---@return string? reason
function M.nickname(session, uid_raw)
    assert(session and type(uid_raw) == "string" and #uid_raw == UID_BYTES,
           "accounts.nickname needs a session and a 16-byte UID")
    local account, why = session.connect("acc:u0")
    if not account then return nil, why end

    local reply, call_why = session.call(account, GET_PROFILE, uid_raw)
    if not reply then
        -- The session may or may not have produced a profile handle; it is
        -- not reused and not replayed.
        return nil, "profile open uncertain: " .. tostring(call_why)
    end
    if reply.result ~= 0 then
        session.close(account)
        return nil, "profile refused: " .. service.describe_result(reply.result)
    end
    if #reply.moves ~= 1 then
        session.close(account)
        return nil, ("profile returned %d handles"):format(#reply.moves)
    end

    local profile = reply.moves[1]
    local base, base_why = session.call(profile, PROFILE_GET_BASE)
    local nickname
    if base and base.result == 0 and #base.out >= PROFILE_BASE_SIZE then
        nickname = base.out:sub(NICKNAME_AT, NICKNAME_AT + NICKNAME_SIZE - 1)
        -- The field is a fixed 0x20 bytes, NUL-padded. Lua 5.1 patterns
        -- cannot carry an embedded NUL in a character class, so the
        -- terminator is found as a plain substring.
        local stop = nickname:find("\0", 1, true)
        if stop then nickname = nickname:sub(1, stop - 1) end
    end
    session.close(profile)
    session.close(account)
    if not nickname then
        if not base then return nil, "nickname uncertain: " .. tostring(base_why) end
        return nil, ("nickname unreadable (result %s, %d bytes)")
            :format(service.describe_result(base.result), #base.out)
    end
    return nickname
end

-- An fsp-srv session, initialised for this process. Kept separate because
-- one session serves every user's save query.
---@param session table service session
---@return integer? root fsp-srv session handle, owned by the caller
---@return string? reason
function M.filesystem_service(session)
    local root, why = session.connect("fsp-srv")
    if not root then return nil, why end
    -- fsp-srv will not answer a process that has not identified itself, and
    -- the PID travels as a descriptor rather than as data.
    local reply, call_why = session.call(root, SET_CURRENT_PROCESS,
                                         string.rep("\0", 8), {pid = true})
    if not reply then return nil, "fsp-srv init uncertain: " .. tostring(call_why) end
    if reply.result ~= 0 then
        session.close(root)
        return nil, "fsp-srv init refused: " .. service.describe_result(reply.result)
    end
    return root
end

-- The SaveDataAttribute naming one user's save of one application.
---@param app_id integer
---@param uid_raw string 16 bytes
---@return string attribute 0x40 bytes
function M.save_attribute(app_id, uid_raw)
    local attribute = bytes.u64(app_id) .. uid_raw .. bytes.u64(0)
        .. string.char(1, 0, 0, 0) .. string.rep("\0", 0x1c)
    assert(#attribute == 0x40, "SaveDataAttribute must be 0x40 bytes")
    return attribute
end

-- Open one user's save of this title. Returns an outcome table rather than
-- nil for an ordinary refusal: "held by the running mount" and "this user
-- has no save for this title" are both answers the survey wants to print.
--
-- On success the caller OWNS the returned handle and must close it.
---@param session table
---@param root integer fsp-srv session handle
---@param app_id integer
---@param uid_raw string 16 bytes
---@return table? outcome {state="open"|"locked"|"unavailable", handle?, result?}
---@return string? reason
function M.open_save(session, root, app_id, uid_raw)
    local attribute = M.save_attribute(app_id, uid_raw)
    -- SaveDataSpaceId 1 = User.
    local reply, why = session.call(root, OPEN_SAVE_DATA_FILESYSTEM,
        string.char(1) .. string.rep("\0", 7) .. attribute)
    if not reply then return nil, "save open uncertain: " .. tostring(why) end

    if reply.result ~= 0 then
        if #reply.moves > 0 then
            return nil, "a refused save still returned a handle; not touched"
        end
        if reply.result % 2 ^ 22 == TARGET_LOCKED then
            return {state = "locked", result = reply.result}
        end
        return {state = "unavailable", result = reply.result}
    end
    if #reply.moves ~= 1 then
        return nil, ("save open returned %d handles"):format(#reply.moves)
    end
    return {state = "open", handle = reply.moves[1]}
end

-- Total and free bytes of an open save.
---@param session table
---@param filesystem integer
---@return table? space {total, free, used}
---@return string? reason
function M.save_space(session, filesystem)
    ---@param command integer
    ---@return integer? size
    ---@return string? reason
    local function size(command)
        local answer, answer_why = session.call_path(filesystem, command, "/")
        if not answer then return nil, answer_why end
        if answer.result ~= 0 or #answer.out < 8 then
            return nil, "result " .. service.describe_result(answer.result)
        end
        return bytes.rd64(answer.out, 0)
    end
    local free, free_why = size(GET_FREE_SPACE)
    local total, total_why = size(GET_TOTAL_SPACE)
    if not (free and total) then
        return nil, ("save space uncertain: free=%s total=%s")
            :format(tostring(free_why), tostring(total_why))
    end
    return {total = total, free = free, used = total - free}
end

-- Every user, with their nickname and their save of this title.
--
-- `contents` asks what each save HOLDS as well as how big it is, which
-- costs one directory walk per account. The running user's own save is
-- held by the live mount and cannot be opened a second time, so it is
-- reported as locked and is never walked.
---@param ffi table
---@param call table native-call surface with declare()
---@param info table resolved image
---@param session table service session
---@param contents boolean? also classify what each save holds
---@return table[]? records
---@return string? reason
function M.survey(ffi, call, info, session, contents)
    local users, why = M.list(ffi, call, info)
    if not users then return nil, why end
    if not info.app_id then
        return nil, "this image declares no app_id, so saves cannot be named"
    end

    local root, root_why = M.filesystem_service(session)
    if not root then return nil, root_why end

    local out = {}
    for _, user in ipairs(users) do
        local record = {uid = user.uid}
        record.nickname, record.nickname_why = M.nickname(session, user.raw)

        local outcome, outcome_why = M.open_save(session, root, info.app_id, user.raw)
        if not outcome then
            record.save = {state = "uncertain", why = outcome_why}
        elseif outcome.state ~= "open" then
            record.save = outcome
        else
            local space, space_why = M.save_space(session, outcome.handle)
            if space then
                space.state = "read"
                record.save = space
            else
                -- The handle is deliberately kept rather than closed after
                -- an uncertain call: closing a session whose state is
                -- unknown is its own hazard.
                record.save = {state = "uncertain", why = space_why,
                               handle = outcome.handle}
            end
            if space and contents then
                record.contents, record.contents_why =
                    filesystem.inspect(session, outcome.handle, info.identity)
            end
            if space then
                local closed, close_why = session.close(outcome.handle)
                if not closed then
                    record.save.close_why = close_why
                end
            end
        end
        out[#out + 1] = record
    end
    session.close(root)
    return out
end

-- One line per user, for an operator reading it over RPC.
---@param records table[] survey records, as M.survey returns them
---@return string report one line per user
function M.describe(records)
    local out = {}
    for _, record in ipairs(records) do
        local name = record.nickname and ("%q"):format(record.nickname)
            or ("(no nickname: %s)"):format(tostring(record.nickname_why))
        local save = record.save or {}
        local detail
        if save.state == "read" then
            detail = ("save %d/%d bytes used")
                :format(save.used or 0, save.total or 0)
        elseif save.state == "locked" then
            detail = "save locked by the running title (this is the current user)"
        elseif save.state == "unavailable" then
            detail = ("no save for this title (%s)")
                :format(service.describe_result(save.result or 0))
        else
            detail = "save " .. tostring(save.state) .. ": " .. tostring(save.why)
        end
        if record.contents then
            detail = detail .. ("  exploit=%s game_save=%s")
                :format(tostring(record.contents.exploit),
                        tostring(record.contents.game_save))
        elseif record.contents_why then
            detail = detail .. "  contents unreadable: " .. tostring(record.contents_why)
        end
        out[#out + 1] = ("%s %s  %s"):format(record.uid, name, detail)
    end
    return table.concat(out, "\n")
end

return M
