-- Who is on the console and what their save of this title looks like.
--
-- The SDK wrappers write into our memory from a count we did not choose, so
-- the listing tests drive real ffi buffers and check that the module
-- notices a wrapper that lies: a count that disagrees with the list, a
-- write past the buffer, a zero or duplicate UID. The service side is a
-- scripted session, because what matters there is the request bytes and
-- which handles get closed.
return function(T, H)
    local check = T.check
    local ffi = require("ffi")
    local accounts = require("launcher.accounts")
    local service = require("launcher.service")
    local offsets = require("launcher.offsets")

    local profile = offsets.by_id("balatro-1.0.1o")
    local sdk_off = profile.sdk
    local SPAN = 0x1a4000
    local image = ffi.new("uint8_t[?]", SPAN)
    ffi.fill(image, SPAN, 0)
    local sdk_base = tonumber(ffi.cast("uintptr_t", image))
    for _, key in ipairs(accounts.OFFSET_KEYS) do
        local bytes = service.unhex(offsets.signature(key)[1])
        ffi.copy(image + sdk_off[key], bytes, #bytes)
    end
    local info = {sdk_base = sdk_base, off = sdk_off, profile = profile.id,
                  app_id = profile.app_id}

    local UID_A = string.rep("\xa1", 16)
    local UID_B = string.rep("\xb2", 16)

    -- A stand-in for the two SDK wrappers. `plan` decides what they report.
    local plan = {count = 2, listed = 2, uids = {UID_A, UID_B},
                  count_result = 0, list_result = 0, overrun = false}
    -- A stand-in for the two SDK wrappers. `plan` decides what they report,
    -- and the offsets say where the image under test keeps them.
    ---@param off table an image's offsets, by key
    ---@return table call a native-call surface answering only at those two
    local function wrappers_at(off)
        return {declare = function(_, _, address)
            if address == sdk_base + off.account_user_count then
                return function(out)
                    if plan.count == nil then return nil end
                    out[0] = plan.count
                    return plan.count_result
                end
            elseif address == sdk_base + off.account_list_users then
                return function(out, buffer, capacity)
                    out[0] = plan.listed
                    for i, uid in ipairs(plan.uids) do
                        if i <= capacity then
                            ffi.copy(buffer + (i - 1) * 16, uid, 16)
                        end
                    end
                    if plan.overrun then
                        -- one byte past the eight-UID window
                        ffi.cast("uint8_t*", buffer)[8 * 16] = 0x01
                    end
                    return plan.list_result
                end
            end
            error("unexpected declare")
        end}
    end
    local call = wrappers_at(sdk_off)

    -- ---------------------------------------------------------- listing
    local users = assert(accounts.list(ffi, call, info))
    check("every user is listed with its UID", #users == 2
          and users[1].uid == string.rep("a1", 16)
          and users[2].raw == UID_B)

    plan.listed = 1
    local mismatch, why = accounts.list(ffi, call, info)
    check("a count that disagrees with the list is refused",
          mismatch == nil and tostring(why):find("disagrees", 1, true))
    plan.listed = 2

    plan.overrun = true
    local overrun, overrun_why = accounts.list(ffi, call, info)
    plan.overrun = false
    check("a wrapper writing outside its buffer is caught",
          overrun == nil and tostring(overrun_why):find("outside its buffer", 1, true))

    plan.uids = {UID_A, string.rep("\0", 16)}
    local zero, zero_why = accounts.list(ffi, call, info)
    check("a zero UID is refused", zero == nil
          and tostring(zero_why):find("zero UID", 1, true))
    plan.uids = {UID_A, UID_A}
    local dupe, dupe_why = accounts.list(ffi, call, info)
    check("a duplicate UID is refused", dupe == nil
          and tostring(dupe_why):find("duplicate", 1, true))
    plan.uids = {UID_A, UID_B}

    plan.count = 9
    local many, many_why = accounts.list(ffi, call, info)
    plan.count = 2
    check("an implausible user count is refused", many == nil
          and tostring(many_why):find("implausible", 1, true))

    plan.count_result = 0x1234
    local refused, refused_why = accounts.list(ffi, call, info)
    plan.count_result = 0
    check("a refused count reports the result code", refused == nil
          and tostring(refused_why):find("user count refused", 1, true))

    plan.count = nil
    local uncertain, uncertain_why = accounts.list(ffi, call, info)
    plan.count = 2
    check("an uncertain native call is not replayed", uncertain == nil
          and tostring(uncertain_why):find("not replayed", 1, true))

    -- An image that declares no account wrappers has no listing at all. A
    -- title that never had them is the example: 1.0.1f used to stand in
    -- here, and passed only while its own wrappers were missing.
    local absent = {sdk_base = sdk_base, off = offsets.by_id("gravity-circuit-v1.0").sdk}
    local none, none_why = accounts.list(ffi, call, absent)
    check("an image declaring no account offsets has no account listing",
          none == nil and tostring(none_why):find("account_user_count", 1, true))

    local saved = image[sdk_off.account_list_users]
    image[sdk_off.account_list_users] = 0x00
    local gated, gated_why = accounts.list(ffi, call, info)
    image[sdk_off.account_list_users] = saved
    check("an image whose account code differs is refused",
          gated == nil and tostring(gated_why):find("account_list_users code", 1, true))

    -- 1.0.1f has its own wrappers, each 1.0.1o's in every instruction but
    -- one `bl`. So the f profile is held to its own encodings: o's bytes at
    -- the f offsets are refused, f's bytes under the shared list are
    -- refused, and f's bytes under f's list are the listing.
    ---@param a string one encoding, hex
    ---@param b string another encoding, hex
    ---@return integer how many four-byte instructions differ
    local function differing_instructions(a, b)
        local n = math.floor(math.abs(#a - #b) / 8)
        for i = 1, math.min(#a, #b), 8 do
            if a:sub(i, i + 7) ~= b:sub(i, i + 7) then n = n + 1 end
        end
        return n
    end
    local f = offsets.by_id("balatro-1.0.1f")
    local f_call = wrappers_at(f.sdk)
    local f_info = {sdk_base = sdk_base, off = f.sdk, signatures = f.signatures}
    local apart = {}
    for _, key in ipairs(accounts.OFFSET_KEYS) do
        apart[#apart + 1] = differing_instructions(
            offsets.signature(key, f)[1], offsets.signature(key)[1])
        local shared = service.unhex(offsets.signature(key)[1])
        ffi.copy(image + f.sdk[key], shared, #shared)
    end
    check("each f wrapper is 1.0.1o's in every instruction but one",
          apart[1] == 1 and apart[2] == 1)
    local foreign, foreign_why = accounts.list(ffi, f_call, f_info)
    check("the f gate refuses 1.0.1o's wrapper bytes at the f offsets",
          foreign == nil
          and tostring(foreign_why):find("account_user_count code", 1, true))
    for _, key in ipairs(accounts.OFFSET_KEYS) do
        local own = service.unhex(offsets.signature(key, f)[1])
        ffi.copy(image + f.sdk[key], own, #own)
    end
    local borrowed, borrowed_why =
        accounts.list(ffi, f_call, {sdk_base = sdk_base, off = f.sdk})
    check("the shared encodings do not admit f's wrapper bytes",
          borrowed == nil
          and tostring(borrowed_why):find("account_user_count code", 1, true))
    local f_users = assert(accounts.list(ffi, f_call, f_info))
    check("the f wrappers list every user under their own encodings",
          #f_users == 2 and f_users[1].uid == string.rep("a1", 16)
          and f_users[2].raw == UID_B)

    -- --------------------------------------------------- the save survey
    -- A scripted session: it records what was asked and hands back what the
    -- script says, so the request bytes and the handle discipline are what
    -- is under test.
    local function scripted(script)
        local s = {asked = {}, closed = {}, open = {}}
        s.connect = function(name)
            s.asked[#s.asked + 1] = {connect = name}
            if script.refuse_connect == name then return nil, name .. " refused" end
            local h = (name == "fsp-srv") and 10 or 20
            s.open[h] = true
            return h
        end
        s.call = function(handle, command, input, opts)
            s.asked[#s.asked + 1] = {handle = handle, command = command,
                                     input = input, opts = opts}
            local answer = script[command]
            if type(answer) == "function" then answer = answer(input) end
            if answer == nil then return nil, "scripted transport loss" end
            if answer.moves then for _, h in ipairs(answer.moves) do s.open[h] = true end end
            return {result = answer.result or 0, out = answer.out or "",
                    moves = answer.moves or {}, copies = {}}
        end
        s.call_path = function(handle, command, path)
            s.asked[#s.asked + 1] = {handle = handle, command = command, path = path}
            local answer = script[command]
            if answer == nil then return nil, "scripted transport loss" end
            return {result = answer.result or 0, out = answer.out or "",
                    moves = {}, copies = {}}
        end
        s.close = function(handle)
            s.closed[#s.closed + 1] = handle
            s.open[handle] = nil
            return true
        end
        return s
    end

    -- The attribute is what names a save; it must be exactly 0x40 bytes
    -- with the application id and UID where fsp-srv reads them.
    local attribute = accounts.save_attribute(0x0100CD801CE5E000, UID_A)
    check("the save attribute is the right shape and names the title",
          #attribute == 0x40
          and service.hex(attribute:sub(1, 8)) == "00e0e51c80cd0001"
          and attribute:sub(9, 24) == UID_A
          and attribute:byte(33) == 1)

    local session = scripted{
        [1] = {result = 0},                              -- SetCurrentProcess
        [51] = {result = 0, moves = {31}},               -- OpenSaveDataFileSystem
        [11] = {result = 0, out = service.u64(0x400000)},-- free
        [12] = {result = 0, out = service.u64(0x1000000)},-- total
    }
    local root_handle = assert(accounts.filesystem_service(session))
    check("fsp-srv is initialised with a PID descriptor, not data",
          root_handle == 10 and session.asked[2].command == 1
          and session.asked[2].opts.pid == true)

    local opened = assert(accounts.open_save(session, root_handle,
                                             0x0100CD801CE5E000, UID_A))
    check("an openable save hands back a handle the caller owns",
          opened.state == "open" and opened.handle == 31)
    local space = assert(accounts.save_space(session, opened.handle))
    check("an open save reports total, free and used",
          space.total == 0x1000000 and space.free == 0x400000
          and space.used == 0xc00000)
    check("the space queries ask for the save root as a path",
          session.asked[4].path == "/" and session.asked[5].path == "/")
    check("opening does not close anything by itself", #session.closed == 0)

    -- The running user's own save is held by the live mount. That refusal
    -- is the survey's way of identifying the current user, not an error.
    -- 0xe02: module 2 (fs), description 7 - TargetLocked.
    local locked = scripted{[1] = {result = 0}, [51] = {result = 0xe02}}
    local lroot = assert(accounts.filesystem_service(locked))
    local lout = assert(accounts.open_save(locked, lroot, 0x0100CD801CE5E000, UID_A))
    check("a save held by the running mount is reported as locked",
          lout.state == "locked" and lout.handle == nil)
    check("and nothing was opened or closed for it", #locked.closed == 0)

    local missing = scripted{[1] = {result = 0}, [51] = {result = 0x7d202}}
    local mroot = assert(accounts.filesystem_service(missing))
    local mout = assert(accounts.open_save(missing, mroot, 0x0100CD801CE5E000, UID_A))
    check("a user with no save for this title is reported as unavailable",
          mout.state == "unavailable")

    -- A refusal that still handed back a handle is a contract violation.
    local bogus = scripted{[1] = {result = 0}, [51] = {result = 0xe02, moves = {44}}}
    local broot = assert(accounts.filesystem_service(bogus))
    local bad, bad_why = accounts.open_save(bogus, broot, 0x0100CD801CE5E000, UID_A)
    check("a refusal that returned a handle is refused in turn",
          bad == nil and tostring(bad_why):find("still returned a handle", 1, true))

    -- An uncertain size query must not report a size it did not read.
    local lost = scripted{[1] = {result = 0}, [51] = {result = 0, moves = {31}},
                          [12] = {result = 0, out = service.u64(1)}}
    local lostroot = assert(accounts.filesystem_service(lost))
    local lostopen = assert(accounts.open_save(lost, lostroot, 0x0100CD801CE5E000, UID_A))
    local lostspace, lost_why = accounts.save_space(lost, lostopen.handle)
    check("an uncertain size query reports rather than guesses",
          lostspace == nil and tostring(lost_why):find("uncertain", 1, true))

    -- ------------------------------------------------------- nicknames
    local base = UID_A .. service.u64(0) .. "Alias" .. string.rep("\0", 0x20 - 5)
    local named = scripted{[5] = {result = 0, moves = {25}},
                           [1] = {result = 0, out = base}}
    local nickname = assert(accounts.nickname(named, UID_A))
    check("the nickname is read from the profile base record",
          nickname == "Alias")
    check("the profile and the account session are both closed",
          #named.closed == 2)

    local nameless = scripted{[5] = {result = 0x1234}}
    local no_name, no_name_why = accounts.nickname(nameless, UID_A)
    check("a refused profile reports its result", no_name == nil
          and tostring(no_name_why):find("profile refused", 1, true))

    -- ---------------------------------------------------------- survey
    local full = scripted{
        [1] = {result = 0}, [51] = {result = 0, moves = {31}},
        [11] = {result = 0, out = service.u64(0x400000)},
        [12] = {result = 0, out = service.u64(0x1000000)},
        [5] = {result = 0, moves = {25}},
    }
    -- GetProfile and SetCurrentProcess are both command 1 on different
    -- sessions, so the script above answers the profile read with the
    -- SetCurrentProcess entry; the survey only needs it to be well-formed.
    local records = assert(accounts.survey(ffi, call, info, full))
    check("the survey covers every user", #records == 2
          and records[1].uid == string.rep("a1", 16))
    check("each record carries a save outcome",
          records[1].save ~= nil and records[2].save ~= nil)
    local text = accounts.describe(records)
    check("describe prints one line per user with the save detail",
          select(2, text:gsub("\n", "")) == 1
          and text:find(string.rep("a1", 16), 1, true) ~= nil)

    local no_app = {sdk_base = sdk_base, off = sdk_off}
    local unnamed, unnamed_why = accounts.survey(ffi, call, no_app, full)
    check("an image without an app id cannot name a save", unnamed == nil
          and tostring(unnamed_why):find("app_id", 1, true))
end
