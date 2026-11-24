-- Writing a build into another account's save.
--
-- The session is scripted, because what matters is exactly which commands
-- the module issues and with what payloads. Two properties carry the most
-- weight and are tested directly:
--
--   * no command outside the allowlist can be sent, so no delete, rename
--     or clean command can reach a save even if the code above it is wrong;
--   * the account the launcher runs as is refused before any handle opens.
---@param T table test harness
---@param H table helpers
---@return nil
return function(T, H)
    local check = T.check
    local install = require("launcher.save_install")

    local UID_TARGET = string.rep("\xc1", 16)
    local UID_RUNNING = string.rep("\xd2", 16)
    local APP_ID, IDENTITY = 0x0100CD801CE5E000, ".lovegame"
    local image = {app_id = APP_ID, identity = IDENTITY, off = {}, sdk_base = 0}

    -- fsp-srv / IFileSystem / IFile command numbers.
    local ROOT, FILESYSTEM, FILE = 100, 150, 200
    local OPEN_SAVE_DATA_FILESYSTEM = 51
    local CREATE_FILE, CREATE_DIRECTORY, GET_ENTRY_TYPE = 0, 2, 7
    local OPEN_FILE, COMMIT = 8, 10
    local FILE_READ, FILE_WRITE, FILE_SET_SIZE, FILE_GET_SIZE = 0, 1, 3, 4
    local PATH_NOT_FOUND = 0x202

    -- A scripted session. `plan` decides what the service answers; `log`
    -- records every command, so a test can assert on what was sent.
    ---@param plan table? what the scripted service should answer
    ---@return table session
    ---@return table plan
    ---@return table log
    local function session_for(plan)
        plan = plan or {}
        plan.existing = plan.existing or {}
        plan.contents = plan.contents or {}
        local log = {}
        local session
        session = {
            log = log,
            handles = {},
            ---@param name string
            ---@return integer? handle
            connect = function(name)
                log[#log + 1] = {what = "connect", name = name}
                return plan.connect_fails and nil or ROOT
            end,
            ---@return boolean owned
            owns = function() return true end,
            ---@param handle integer
            ---@return boolean closed
            close = function(handle)
                log[#log + 1] = {what = "close", handle = handle}
                return true
            end,
            ---@return table released
            close_all = function()
                log[#log + 1] = {what = "close_all"}
                return {closed = {}, failed = {}}
            end,
            ---@param handle integer
            ---@param command integer
            ---@param input string?
            ---@param opts table?
            ---@return table reply
            call = function(handle, command, input, opts)
                log[#log + 1] = {what = "call", handle = handle, command = command,
                                 input = input, opts = opts}
                -- Command numbers collide across interfaces: 1 is
                -- SetCurrentProcess on fsp-srv and Write on a file. The
                -- handle says which interface is being addressed.
                if handle == ROOT then
                    if command == OPEN_SAVE_DATA_FILESYSTEM then
                        if plan.save_result then
                            return {result = plan.save_result, moves = {}, out = "", recv = ""}
                        end
                        return {result = 0, moves = {FILESYSTEM}, out = "", recv = ""}
                    end
                    return {result = plan.set_process_result or 0, moves = {},
                            out = "", recv = ""}
                elseif handle == FILESYSTEM then
                    if command == COMMIT then
                        plan.committed = (plan.committed or 0) + 1
                        return {result = plan.commit_result or 0, moves = {}, out = "", recv = ""}
                    end
                    return {result = 0, moves = {}, out = "", recv = ""}
                end
                if command == FILE_WRITE then
                    plan.written = (plan.written or 0) + #((opts or {}).send or "")
                    return {result = plan.write_result or 0, moves = {}, out = "", recv = ""}
                elseif command == FILE_GET_SIZE then
                    local size = plan.read_size or 0
                    local out = {}
                    for i = 0, 7 do
                        out[#out + 1] = string.char(math.floor(size / 2 ^ (8 * i)) % 256)
                    end
                    return {result = 0, moves = {}, out = table.concat(out), recv = ""}
                elseif command == FILE_READ then
                    local at = plan.read_at or 0
                    local want = (opts or {}).recv_size or 0
                    plan.read_at = at + want
                    return {result = 0, moves = {}, out = "",
                            recv = (plan.contents.data or ""):sub(at + 1, at + want)}
                elseif command == FILE_SET_SIZE then
                    plan.set_size = (input or ""):byte(1)
                    return {result = plan.set_size_result or 0, moves = {}, out = "", recv = ""}
                end
                return {result = 0, moves = {}, out = "", recv = ""}
            end,
            ---@param handle integer
            ---@param command integer
            ---@param path string
            ---@param input string?
            ---@return table reply
            call_path = function(handle, command, path, input)
                log[#log + 1] = {what = "call_path", handle = handle, command = command,
                                 path = path, input = input}
                if command == GET_ENTRY_TYPE then
                    return {result = plan.existing[path] and 0 or PATH_NOT_FOUND,
                            moves = {}, out = "\1\0\0\0", recv = ""}
                elseif command == OPEN_FILE then
                    if plan.open_result then
                        return {result = plan.open_result, moves = {}, out = "", recv = ""}
                    end
                    return {result = 0, moves = {plan.file_handle or FILE}, out = "", recv = ""}
                elseif command == CREATE_DIRECTORY then
                    return {result = plan.mkdir_result or 0, moves = {}, out = "", recv = ""}
                elseif command == CREATE_FILE then
                    plan.created = plan.created or {}
                    plan.created[path] = input
                    return {result = plan.create_result or 0, moves = {}, out = "", recv = ""}
                end
                return {result = 0, moves = {}, out = "", recv = ""}
            end,
        }
        return session, plan, log
    end

    ---@param log table[] recorded service calls
    ---@param what string? only entries of this kind
    ---@return integer[] commands
    local function commands(log, what)
        local out = {}
        for _, entry in ipairs(log) do
            if entry.command and (not what or entry.what == what) then
                out[#out + 1] = entry.command
            end
        end
        return out
    end

    -- ------------------------------------------------------- compatibility
    local ok = install.compatible(image, {app_id = APP_ID, identity = IDENTITY})
    check("an archive for this title is compatible", ok == true)

    local wrong_app, wrong_app_why = install.compatible(image,
        {app_id = 0x01008D9019128000, identity = IDENTITY})
    check("an archive for another application is refused", wrong_app == false
          and tostring(wrong_app_why):find("but this title is", 1, true))

    local wrong_identity, wrong_identity_why = install.compatible(image,
        {app_id = APP_ID, identity = ".Gravity Circuit"})
    check("an archive with another save identity is refused",
          wrong_identity == false
          and tostring(wrong_identity_why):find("does not match", 1, true))

    local nothing, nothing_why = install.compatible(image, nil)
    check("an archive declaring no identity is refused", nothing == false
          and tostring(nothing_why):find("no archive identity", 1, true))

    local no_image, no_image_why = install.compatible({}, {app_id = APP_ID,
                                                          identity = IDENTITY})
    check("an image declaring no application id is refused", no_image == false
          and tostring(no_image_why):find("no application id", 1, true))

    -- ------------------------------------------------------ the running slot
    do
        local session, _, log = session_for()
        local writer, why = install.open(session, image, UID_RUNNING, UID_RUNNING)
        check("the running account's slot is refused", writer == nil
              and tostring(why):find("running as", 1, true))
        check("refusing the running slot opens nothing at all", #log == 0)
    end

    do
        local session = session_for()
        local writer, why = install.open(session, image, "short", UID_RUNNING)
        check("a malformed uid is refused", writer == nil
              and tostring(why):find("sixteen raw bytes", 1, true))
    end

    do
        local session = session_for({save_result = 0xe02})   -- TargetLocked
        local writer, why = install.open(session, image, UID_TARGET, UID_RUNNING)
        check("a save held by a live mount is refused", writer == nil
              and tostring(why):find("live mount", 1, true))
    end

    do
        local session = session_for({save_result = 0x7d402})  -- TargetNotFound
        local writer, why = install.open(session, image, UID_TARGET, UID_RUNNING)
        check("an account with no save for this title is refused, not created",
              writer == nil and tostring(why):find("no usable save", 1, true))
    end

    -- ------------------------------------------------------------ writing
    do
        local session, plan, log = session_for()
        local writer = assert(install.open(session, image, UID_TARGET, UID_RUNNING))
        local written, why = writer.put("/.lovegame/launcher/app.lua", "hello", 0, 5)
        check("a new file is written", written == 5, why)
        local made = {}
        for _, entry in ipairs(log) do
            if entry.command == CREATE_DIRECTORY then made[#made + 1] = entry.path end
        end
        check("its parent directories are created first, shallowest first",
              #made == 2 and made[1] == "/.lovegame"
              and made[2] == "/.lovegame/launcher")
        check("a file absent from the save is created",
              plan.created and plan.created["/.lovegame/launcher/app.lua"] ~= nil)
        check("the write is flushed and the handle closed", plan.written == 5
              and log[#log].what == "close")
        -- Scoped per interface, because command numbers collide: DeleteFile
        -- is 1 on an IFileSystem and Write is 1 on an IFile.
        ---@return boolean clean
        local function only_allowed_commands()
                  local fs_ok = {[CREATE_FILE] = true, [CREATE_DIRECTORY] = true,
                                 [GET_ENTRY_TYPE] = true, [OPEN_FILE] = true,
                                 [COMMIT] = true, [11] = true, [12] = true}
                  local file_ok = {[FILE_READ] = true, [FILE_WRITE] = true,
                                   [FILE_SET_SIZE] = true, [FILE_GET_SIZE] = true}
                  for _, entry in ipairs(log) do
                      if entry.handle == FILESYSTEM and entry.command
                         and not fs_ok[entry.command] then return false end
                      if entry.handle == FILE and entry.command
                         and not file_ok[entry.command] then return false end
                  end
            return true
        end
        check("no destructive filesystem command is ever issued", only_allowed_commands())
    end

    do
        local session, plan = session_for({existing = {["/.lovegame/conf.lua"] = true}})
        local writer = assert(install.open(session, image, UID_TARGET, UID_RUNNING))
        local written = writer.put("/.lovegame/conf.lua", "abc", 0, 3)
        check("a file already in the save is overwritten, not created",
              written == 3 and (plan.created == nil
                                or plan.created["/.lovegame/conf.lua"] == nil))
        check("overwriting truncates to the new length", plan.set_size == 3)
    end

    do
        local session, plan, log = session_for()
        local writer = assert(install.open(session, image, UID_TARGET, UID_RUNNING))
        local written = writer.put("/.lovegame/big", string.rep("x", 3000), 0, 3000)
        local writes = 0
        for _, entry in ipairs(log) do
            if entry.handle == FILE and entry.command == FILE_WRITE then
                writes = writes + 1
            end
        end
        check("a payload larger than the send buffer is split", written == 3000
              and plan.written == 3000 and writes == math.ceil(3000 / install.CHUNK))
    end

    do
        local session, _, log = session_for()
        local writer = assert(install.open(session, image, UID_TARGET, UID_RUNNING))
        writer.put("/.lovegame/data", "bytes", 0, 5)
        writer.checksum("/.lovegame/data")
        local modes = {}
        for _, entry in ipairs(log) do
            if entry.handle == FILE and entry.opts then
                if entry.opts.send then modes[#modes + 1] = entry.opts.send_mode end
                if entry.opts.recv_size then modes[#modes + 1] = entry.opts.recv_mode end
            end
        end
        -- The FS sysmodule declares IFile::Read OutMapAliasNS and
        -- IFile::Write InMapAliasNS. Any other transfer mode makes the
        -- server close the session instead of replying, so this is pinned.
        local all_non_secure = #modes > 0
        for _, mode in ipairs(modes) do
            if mode ~= 1 then all_non_secure = false end
        end
        check("file data travels non-secure, as the server demands",
              all_non_secure)
    end

    do
        local session, plan = session_for()
        local writer = assert(install.open(session, image, UID_TARGET, UID_RUNNING))
        writer.put("/.lovegame/a", "tail", 100, 104)
        check("a later slice neither creates nor resizes the file",
              plan.created == nil and plan.set_size == nil)
    end

    do
        local session = session_for({write_result = 0x1234})
        local writer = assert(install.open(session, image, UID_TARGET, UID_RUNNING))
        local written, why = writer.put("/.lovegame/a", "x", 0, 1)
        check("a refused write reports the result code", written == nil
              and tostring(why):find("Write", 1, true))
    end

    do
        local session = session_for({open_result = 0x7d402})
        local writer = assert(install.open(session, image, UID_TARGET, UID_RUNNING))
        local written, why = writer.put("/.lovegame/a", "x", 0, 1)
        check("a refused open does not write", written == nil
              and tostring(why):find("OpenFile", 1, true))
    end

    do
        local session, plan = session_for()
        local writer = assert(install.open(session, image, UID_TARGET, UID_RUNNING))
        check("a commit is a commit", writer.commit() == true and plan.committed == 1)
        local failing, fail_plan = session_for({commit_result = 0x1234})
        local writer2 = assert(install.open(failing, image, UID_TARGET, UID_RUNNING))
        local committed, commit_why = writer2.commit()
        check("a refused commit is reported", committed == nil
              and tostring(commit_why):find("Commit refused", 1, true)
              and fail_plan.committed == 1)
    end

    -- --------------------------------------------------------- verification
    do
        local payload = "the quick brown fox"
        local session = session_for({read_size = #payload, contents = {data = payload}})
        local writer = assert(install.open(session, image, UID_TARGET, UID_RUNNING))
        local crc, size = writer.checksum("/.lovegame/conf.lua")
        check("a file read back reports its size", size == #payload)
        check("and its CRC-32 matches the known value of the bytes",
              crc == install.crc32(payload))
    end

    -- ------------------------------------------------------------ helpers
    check("CRC-32 matches the published check value",
          install.crc32("123456789") == 0xcbf43926)
    check("CRC-32 of nothing is zero", install.crc32("") == 0)

    local decoded = install.decode_base64("aGVsbG8gd29ybGQ=")
    check("base64 decodes", decoded == "hello world")
    local roundtrip = install.decode_base64("AAECAwQFBgc=")
    check("base64 decodes bytes with high bits and padding",
          roundtrip == "\0\1\2\3\4\5\6\7")
    local bad, bad_why = install.decode_base64("abc")
    check("base64 of a bad length is refused", bad == nil
          and tostring(bad_why):find("multiple of four", 1, true))
    local stray, stray_why = install.decode_base64("ab!d")
    check("base64 with a stray character is refused", stray == nil
          and tostring(stray_why):find("stray", 1, true))

    ---@return boolean ok
    local function ancestors_are_ordered()
        local got = install.ancestors("/.lovegame/launcher/assets/font.bin")
        return #got == 3 and got[1] == "/.lovegame"
            and got[2] == "/.lovegame/launcher"
            and got[3] == "/.lovegame/launcher/assets"
    end
    check("ancestors walks every parent, shallowest first", ancestors_are_ordered())
    check("a file at the save root has no ancestors but the root itself",
          #install.ancestors("/conf.lua") == 0)
end
