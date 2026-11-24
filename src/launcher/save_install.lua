-- Writing a save archive into ANOTHER account's save for this title.
--
-- The launcher can already read every account's save (launcher/accounts.lua).
-- This module adds the write half, so a build can be installed into a second
-- account's slot from the host while the title runs in the first. That keeps
-- a known-good slot untouched: if the new build does not boot, the account
-- that is running right now still does.
--
-- THIS MODULE CANNOT DELETE ANYTHING. The filesystem commands it is allowed
-- to issue are an allowlist checked on every call, and DeleteFile,
-- DeleteDirectory, DeleteDirectoryRecursively, CleanDirectoryRecursively,
-- RenameFile and RenameDirectory are not in it. A file already in the save
-- that the archive does not carry is left exactly as it was; a file the
-- archive does carry is overwritten in place. Overwriting shortens a longer
-- file with SetSize, which is part of replacing its contents, not a delete.
--
-- The caller must pass the archive's declared application id and save
-- identity. They are checked against the resolved image before a single
-- byte is written, so an archive built for another title is refused here as
-- well as on the host.
--
-- Needs an image whose profile declares the service and account offsets.
local service = require("launcher.service")
local accounts = require("launcher.accounts")
local bytes = require("launcher.bytes")

local M = {}

-- nn::fs::IFileSystem commands this module may issue. The allowlist is the
-- safety property: no destructive command has a number in here, so none can
-- be sent even by a mistake in the code above it.
local CREATE_FILE, CREATE_DIRECTORY, GET_ENTRY_TYPE = 0, 2, 7
local OPEN_FILE, COMMIT, GET_FREE_SPACE = 8, 10, 11
local GET_TOTAL_SPACE = 12
local FILESYSTEM_ALLOWED = {
    [CREATE_FILE] = "CreateFile",
    [CREATE_DIRECTORY] = "CreateDirectory",
    [GET_ENTRY_TYPE] = "GetEntryType",
    [OPEN_FILE] = "OpenFile",
    [COMMIT] = "Commit",
    [GET_FREE_SPACE] = "GetFreeSpaceSize",
    [GET_TOTAL_SPACE] = "GetTotalSpaceSize",
}

-- nn::fs::IFile commands.
local FILE_READ, FILE_WRITE, FILE_SET_SIZE, FILE_GET_SIZE = 0, 1, 3, 4
local FILE_ALLOWED = {
    [FILE_READ] = "Read",
    [FILE_WRITE] = "Write",
    [FILE_SET_SIZE] = "SetSize",
    [FILE_GET_SIZE] = "GetSize",
}

-- File data travels NON-SECURE. This is not a choice: the FS sysmodule's own
-- per-command metadata declares IFile::Read as OutMapAliasNS and
-- IFile::Write as InMapAliasNS, and a map-alias descriptor sent with any
-- other transfer mode makes the server close the session rather than reply.
-- IDirectory::Read is plain OutMapAlias, which is why directory listings
-- work with the default mode and file I/O does not.
local NON_SECURE = 1

-- fs results, as module 2 plus description times 512.
local PATH_NOT_FOUND, PATH_ALREADY_EXISTS = 0x202, 0x402
-- OpenMode bits, and the Write option whose bit 0 asks for a flush.
local OPEN_READ, OPEN_WRITE = 1, 2
local WRITE_FLUSH = 1
-- A whole-file write is split to fit the session's map-alias send buffer.
M.CHUNK = 0x800

---@param v integer
---@return string four little-endian bytes
local function u32le(v)
    return string.char(v % 256, math.floor(v / 256) % 256,
                       math.floor(v / 65536) % 256,
                       math.floor(v / 16777216) % 256)
end

---@param v integer
---@return string eight little-endian bytes
local function u64le(v)
    return u32le(v % 4294967296) .. u32le(math.floor(v / 4294967296))
end

local CRC_TABLE
---@return integer[] table the lazily built CRC-32 lookup table
local function crc_table()
    if CRC_TABLE then return CRC_TABLE end
    local t = {}
    for i = 0, 255 do
        local c = i
        for _ = 1, 8 do
            if bit.band(c, 1) == 1 then
                c = bit.bxor(0xedb88320, bit.rshift(c, 1))
            else
                c = bit.rshift(c, 1)
            end
        end
        t[i] = c
    end
    CRC_TABLE = t
    return t
end

-- CRC-32 of a string, so the host can verify what landed in the save
-- without the console sending the bytes back.
---@param s string
---@return integer crc
function M.crc32(s)
    local crc = bit.bnot(0)
    for i = 1, #s do
        crc = bit.bxor(bit.rshift(crc, 8),
                       crc_table()[bit.band(bit.bxor(crc, s:byte(i)), 0xff)])
    end
    -- bit operations yield a SIGNED 32-bit result, and the host compares
    -- this against zlib's unsigned value, so it is widened here.
    local final = bit.bnot(crc)
    if final < 0 then final = final + 4294967296 end
    return final
end

local B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
local B64_INDEX
---@param s string base64 text
---@return string? bytes
---@return string? reason
function M.decode_base64(s)
    if not B64_INDEX then
        B64_INDEX = {}
        for i = 1, #B64 do B64_INDEX[B64:sub(i, i)] = i - 1 end
    end
    s = s:gsub("%s", "")
    local padding = #s - (s:gsub("=+$", "")):len()
    if #s % 4 ~= 0 then return nil, "base64 length is not a multiple of four" end
    local out = {}
    for i = 1, #s, 4 do
        local n = 0
        for j = 0, 3 do
            local ch = s:sub(i + j, i + j)
            local v = ch == "=" and 0 or B64_INDEX[ch]
            if not v then return nil, ("base64 has a stray %q"):format(ch) end
            n = n * 64 + v
        end
        out[#out + 1] = string.char(math.floor(n / 65536) % 256,
                                    math.floor(n / 256) % 256, n % 256)
    end
    local bytes = table.concat(out)
    return bytes:sub(1, #bytes - padding)
end

-- Every ancestor directory of a save path, shallowest first.
---@param path string an absolute save path
---@return string[] directories
function M.ancestors(path)
    local parts, out = {}, {}
    for piece in path:gmatch("[^/]+") do parts[#parts + 1] = piece end
    for i = 1, #parts - 1 do
        out[#out + 1] = "/" .. table.concat(parts, "/", 1, i)
    end
    return out
end

---@param info table? resolved image
---@return boolean ok
---@return string? reason
function M.available(info)
    local ok, why = service.available(info)
    if not ok then return false, why end
    return accounts.available(info)
end

-- An archive may only be written into the title it was built for.
---@param info table resolved image
---@param declared table {app_id, identity}
---@return boolean ok
---@return string? reason
function M.compatible(info, declared)
    if type(declared) ~= "table" then return false, "no archive identity declared" end
    if not (info and info.app_id and info.identity) then
        return false, "this image declares no application id or save identity"
    end
    if declared.app_id ~= info.app_id then
        return false, ("archive is for application %016x but this title is %016x")
            :format(declared.app_id or 0, info.app_id)
    end
    if declared.identity ~= info.identity then
        return false, ("archive save identity %q does not match this title's %q")
            :format(tostring(declared.identity), tostring(info.identity))
    end
    return true
end

-- Open one account's save for writing.
--
-- The running account is refused outright. Its save is held by the live
-- mount, so fsp-srv would refuse it anyway with TargetLocked, but the point
-- is to make the launcher's own slot unwritable by construction rather than
-- by relying on a service error.
---@param session table service session
---@param info table resolved image
---@param uid_raw string 16 raw uid bytes
---@param running_uid string? the running account's 16 raw uid bytes
---@return table? writer
---@return string? reason
function M.open(session, info, uid_raw, running_uid)
    if type(uid_raw) ~= "string" or #uid_raw ~= 16 then
        return nil, "a uid is sixteen raw bytes"
    end
    if running_uid and running_uid == uid_raw then
        return nil, "that is the account this title is running as; refused"
    end

    local root, root_why = accounts.filesystem_service(session)
    if not root then return nil, root_why end
    local outcome, fs_why = accounts.open_save(session, root, info.app_id, uid_raw)
    if not outcome then
        session.close(root)
        return nil, fs_why
    end
    -- A save held by a live mount belongs to an account that is playing.
    -- Reported separately from a save that is simply not there, because the
    -- operator can act on each: stop playing, or launch the title once.
    if outcome.state == "locked" then
        session.close(root)
        return nil, "that account's save is held by a live mount; refused"
    end
    if outcome.state ~= "open" then
        session.close(root)
        return nil, ("that account has no usable save for this title: %s")
            :format(service.describe_result(outcome.result or 0))
    end
    local filesystem = outcome.handle

    local self = {root = root, filesystem = filesystem}

    ---@param command integer
    ---@param path string
    ---@param input string?
    ---@return table? reply
    ---@return string? reason
    local function fs_path(command, path, input)
        assert(FILESYSTEM_ALLOWED[command],
               ("filesystem command %d is not on the allowlist"):format(command))
        return session.call_path(filesystem, command, path, input)
    end

    -- A filesystem command that takes no path. Guarded like the rest: the
    -- allowlist is only a safety property if nothing can go around it.
    ---@param command integer
    ---@param input string?
    ---@return table? reply
    ---@return string? reason
    local function fs_call(command, input)
        assert(FILESYSTEM_ALLOWED[command],
               ("filesystem command %d is not on the allowlist"):format(command))
        return session.call(filesystem, command, input or "")
    end

    ---@param handle integer
    ---@param command integer
    ---@param input string
    ---@param opts table?
    ---@return table? reply
    ---@return string? reason
    local function file_call(handle, command, input, opts)
        assert(FILE_ALLOWED[command],
               ("file command %d is not on the allowlist"):format(command))
        return session.call(handle, command, input, opts)
    end

    -- Create every missing ancestor directory. A directory that already
    -- exists is not an error and is left alone.
    ---@param path string
    ---@return boolean? ok
    ---@return string? reason
    function self.ensure_directories(path)
        for _, directory in ipairs(M.ancestors(path)) do
            local reply, why = fs_path(CREATE_DIRECTORY, directory)
            if not reply then
                return nil, ("CreateDirectory %s: %s"):format(directory, tostring(why))
            end
            if reply.result ~= 0 and reply.result ~= PATH_ALREADY_EXISTS then
                return nil, ("CreateDirectory %s refused: %s")
                    :format(directory, service.describe_result(reply.result))
            end
        end
        return true
    end

    ---@param path string
    ---@return boolean? exists
    ---@return string? reason
    function self.exists(path)
        local reply, why = fs_path(GET_ENTRY_TYPE, path)
        if not reply then
            return nil, ("GetEntryType %s: %s"):format(path, tostring(why))
        end
        if reply.result == PATH_NOT_FOUND then return false end
        if reply.result ~= 0 then
            return nil, ("GetEntryType %s refused: %s")
                :format(path, service.describe_result(reply.result))
        end
        return true
    end

    -- Write one slice of a file, creating or resizing it when the slice
    -- starts at zero. Returns the number of bytes written.
    ---@param path string absolute save path
    ---@param data string the slice
    ---@param offset integer byte offset of this slice within the file
    ---@param total integer the file's final size
    ---@return integer? written
    ---@return string? reason
    function self.put(path, data, offset, total)
        if offset == 0 then
            local ok, dir_why = self.ensure_directories(path)
            if not ok then return nil, dir_why end
            local there, exists_why = self.exists(path)
            if there == nil then return nil, exists_why end
            if not there then
                local reply, why = fs_path(CREATE_FILE, path,
                                           u32le(0) .. u32le(0) .. u64le(total))
                if not reply then
                    return nil, ("CreateFile %s: %s"):format(path, tostring(why))
                end
                if reply.result ~= 0 and reply.result ~= PATH_ALREADY_EXISTS then
                    return nil, ("CreateFile %s refused: %s")
                        :format(path, service.describe_result(reply.result))
                end
            end
        end

        local opened, open_why = fs_path(OPEN_FILE, path, u32le(OPEN_READ + OPEN_WRITE))
        if not opened then
            return nil, ("OpenFile %s: %s"):format(path, tostring(open_why))
        end
        if opened.result ~= 0 then
            return nil, ("OpenFile %s refused: %s")
                :format(path, service.describe_result(opened.result))
        end
        local handle = opened.moves and opened.moves[1]
        if not handle then return nil, "OpenFile returned no file handle" end

        ---@param written integer?
        ---@param reason string?
        ---@return integer? written
        ---@return string? reason
        local function done(written, reason)
            local closed, close_why = session.close(handle)
            if not closed and written then return nil, close_why end
            return written, reason
        end

        -- Replacing contents means the file must end where the new contents
        -- end, so a longer previous version is truncated before the write.
        if offset == 0 then
            local sized, size_why = file_call(handle, FILE_SET_SIZE, u64le(total))
            if not sized then
                return done(nil, ("SetSize %s to %d: %s")
                    :format(path, total, tostring(size_why)))
            end
            if sized.result ~= 0 then
                return done(nil, ("SetSize %s refused: %s")
                    :format(path, service.describe_result(sized.result)))
            end
        end

        local at = 0
        while at < #data do
            local slice = data:sub(at + 1, at + M.CHUNK)
            local reply, why = file_call(handle, FILE_WRITE,
                u32le(WRITE_FLUSH) .. u32le(0) .. u64le(offset + at) .. u64le(#slice),
                {send = slice, send_mode = NON_SECURE})
            if not reply then
                return done(nil, ("Write %s at %d, %d bytes: %s")
                    :format(path, offset + at, #slice, tostring(why)))
            end
            if reply.result ~= 0 then
                return done(nil, ("Write %s at %d refused: %s")
                    :format(path, offset + at, service.describe_result(reply.result)))
            end
            at = at + #slice
        end
        return done(at)
    end

    -- Read a file back and return its CRC-32, so the host can prove what
    -- landed without the bytes crossing the network again.
    ---@param path string
    ---@return integer? crc
    ---@return integer|string? size_or_reason
    function self.checksum(path)
        local opened, open_why = fs_path(OPEN_FILE, path, u32le(OPEN_READ))
        if not opened then return nil, open_why end
        if opened.result ~= 0 then
            return nil, ("OpenFile %s refused: %s")
                :format(path, service.describe_result(opened.result))
        end
        local handle = opened.moves and opened.moves[1]
        if not handle then return nil, "OpenFile returned no file handle" end

        local sized, size_why = file_call(handle, FILE_GET_SIZE, "", {recv_size = 0})
        if not sized then session.close(handle); return nil, size_why end
        if #(sized.out or "") < 8 then
            session.close(handle)
            return nil, "GetSize returned no size"
        end
        local size = bytes.rd64(sized.out, 0)

        local crc, at = M.crc32(""), 0
        local pieces = {}
        while at < size do
            local wanted = math.min(M.CHUNK, size - at)
            local reply, why = file_call(handle, FILE_READ,
                u32le(0) .. u32le(0) .. u64le(at) .. u64le(wanted),
                {recv_size = wanted, recv_mode = NON_SECURE})
            if not reply then session.close(handle); return nil, why end
            if reply.result ~= 0 then
                session.close(handle)
                return nil, ("Read %s at %d refused: %s")
                    :format(path, at, service.describe_result(reply.result))
            end
            pieces[#pieces + 1] = (reply.recv or ""):sub(1, wanted)
            at = at + wanted
        end
        local closed, close_why = session.close(handle)
        if not closed then return nil, close_why end
        crc = M.crc32(table.concat(pieces))
        return crc, size
    end

    -- Without a commit the writes are journalled but not durable.
    ---@return boolean? ok
    ---@return string? reason
    function self.commit()
        local reply, why = fs_call(COMMIT)
        if not reply then return nil, why end
        if reply.result ~= 0 then
            return nil, "Commit refused: " .. service.describe_result(reply.result)
        end
        return true
    end

    -- Space is reported by the shared account helper, so the installer and
    -- the survey cannot disagree about how full a save is.
    ---@return table? space {total, free, used}
    ---@return string? reason
    function self.space()
        return accounts.save_space(session, filesystem)
    end

    ---@return nil
    function self.close()
        session.close(filesystem)
        session.close(root)
    end

    return self
end

return M
