-- The service transport, exercised end to end against a fake kernel.
--
-- Real ffi, real pages, real request encoding and reply decoding: only the
-- three SVC wrappers are stand-ins, and they read the request we actually
-- built and write the reply we would actually have to parse. That covers
-- the parts no console test could reach cheaply - descriptor layout, the
-- receive guards, and handle discipline.
---@param T table test harness
---@param H table test host
---@return nil
return function(T, H)
    local check = T.check
    local ffi = require("ffi")
    local service = require("launcher.service")
    local offsets = require("launcher.offsets")

    local profile = offsets.by_id("balatro-1.0.1o")
    local sdk_off = profile.sdk

    -- The console's user address space is 39 bits wide and the module
    -- enforces that on every descriptor. These pages are host heap
    -- allocations well above it, so the bound is widened for the test and
    -- checked separately below.
    local console_limit = service.ADDRESS_LIMIT
    service.ADDRESS_LIMIT = 2 ^ 63

    -- Fake callables exercise the selected profile's RVAs without reading
    -- or planting executable SDK code in the host test.
    local image = ffi.new("uint8_t[16]")
    local sdk_base = tonumber(ffi.cast("uintptr_t", image))

    local info = {sdk_base = sdk_base, off = sdk_off,
                  profile = profile.id, app_id = profile.app_id}

    -- ------------------------------------------------------- fake kernel
    local kernel = {sent = {}, next_handle = 100, reply = nil,
                    service_handle = 77, fail_send = false, send_result = 0}
    ---@param result integer result code
    ---@param moves integer[] moved handles
    ---@param payload string? reply data
    ---@return string packet
    local function reply_packet(result, moves, payload)
        -- Build an SFCO reply the way a service would.
        local buf = {}
        for i = 1, 256 do buf[i] = 0 end
        ---@param at integer buffer index
        ---@param v integer word
        ---@return nil
        local function u32(at, v)
            for i = 0, 3 do buf[at + i] = v % 256; v = math.floor(v / 256) end
        end
        local at = 9
        if #moves > 0 then
            u32(5, 2 ^ 31)
            u32(at, #moves * 32); at = at + 4
            for _, h in ipairs(moves) do u32(at, h); at = at + 4 end
        end
        at = math.floor((at - 1 + 15) / 16) * 16 + 1
        for i = 1, 4 do buf[at + i - 1] = ("SFCO"):byte(i) end
        u32(at + 8, result)
        payload = payload or ""
        for i = 1, #payload do buf[at + 16 + i - 1] = payload:byte(i) end
        local out = {}
        for i = 1, 256 do out[i] = string.char(buf[i]) end
        return table.concat(out)
    end

    ---@param _ any unused return type
    ---@param _ any unused argument types
    ---@param address integer native address
    ---@return function callable
    local call = {declare = function(_, _, address)
        local which
        for _, key in ipairs(service.OFFSET_KEYS) do
            if address == sdk_base + sdk_off[key] then which = key end
        end
        if which == "svc_get_service" then
            ---@param out cdata handle output
            ---@param name cdata service name
            ---@param len integer service name length
            ---@return integer result code
            return function(out, name, len)
                kernel.requested = ffi.string(name, len)
                out[0] = kernel.service_handle
                return 0
            end
        elseif which == "svc_send_sync" then
            ---@param handle integer service handle
            ---@param page cdata request page
            ---@param size integer request size
            ---@return integer? result code
            return function(handle, page, size)
                if kernel.fail_send then return nil end
                kernel.sent[#kernel.sent + 1] = {
                    handle = handle, size = tonumber(size),
                    request = ffi.string(ffi.cast("const char*", page), 256)}
                if kernel.send_result == 0 then
                    ffi.copy(ffi.cast("void*", page),
                             kernel.reply or reply_packet(0, {}, ""), 256)
                end
                -- A service that writes its receive buffer does so here.
                if kernel.writes_recv then kernel.writes_recv() end
                return kernel.send_result
            end
        elseif which == "svc_close_handle" then
            ---@param handle integer service handle
            ---@return integer result code
            return function(handle)
                kernel.closed = kernel.closed or {}
                kernel.closed[#kernel.closed + 1] = handle
                return 0
            end
        end
        error("unexpected declare at " .. tostring(address))
    end}

    -- ------------------------------------------------------ availability
    check("an image declaring the SVC wrappers has service IPC",
          service.available(info) == true)
    local bare = {sdk_base = sdk_base, off = offsets.by_id("balatro-1.0.1f").sdk}
    local absent, absent_why = service.available(bare)
    check("an image without them has none, and says which",
          absent == false and tostring(absent_why):find("svc_get_service", 1, true))
    local refused, refused_why = service.open(ffi, call, bare)
    check("open refuses such an image instead of borrowing addresses",
          refused == nil and tostring(refused_why):find("declares no", 1, true))

    local missing_sync = setmetatable({svc_send_sync=false},{__index=sdk_off})
    local wrong, wrong_why = service.open(ffi, call,
        {sdk_base=sdk_base,off=missing_sync})
    check("open refuses a profile without the sync-send offset",
          wrong == nil and tostring(wrong_why):find("svc_send_sync", 1, true))

    -- --------------------------------------------------------- a session
    local session = assert(service.open(ffi, call, info, 0x2000))
    check("the receive capacity leaves room for both guards",
          session.capacity() == 0x2000 - 64)

    local handle = session.connect("acc:u0")
    check("connect acquires and tracks the handle",
          handle == 77 and kernel.requested == "acc:u0" and session.owns(77))
    check("an untracked handle cannot be used",
          select(1, pcall(session.call, 999, 0)) == false)

    -- Inline input lands where a service reads it, after the SFCI magic.
    kernel.reply = reply_packet(0, {}, "ABCD")
    local reply = assert(session.call(handle, 5, string.rep("\xab", 16)))
    local request = kernel.sent[#kernel.sent].request
    check("the request is a 4 KiB page carrying an SFCI header",
          kernel.sent[#kernel.sent].size == 4096
          and request:find("SFCI", 1, true) ~= nil)
    local sfci = request:find("SFCI", 1, true)
    check("the command id and inline input are where the ABI puts them",
          request:byte(sfci + 8) == 5
          and request:sub(sfci + 16, sfci + 31) == string.rep("\xab", 16))
    check("the reply payload comes back", reply.result == 0
          and reply.out:sub(1, 4) == "ABCD")

    -- Moved handles are adopted, so they can be closed later.
    kernel.reply = reply_packet(0, {321}, "")
    local moved = assert(session.call(handle, 5))
    check("a moved handle is tracked on arrival",
          moved.moves[1] == 321 and session.owns(321))

    -- A path argument travels as a POINTER buffer, not a map-alias one.
    kernel.reply = reply_packet(0, {}, service.u64(0x4000))
    local space = assert(session.call_path(321, 11, "/"))
    request = kernel.sent[#kernel.sent].request
    local word = request:byte(9) + request:byte(10) * 256
                 + request:byte(11) * 65536 + request:byte(12) * 16777216
    -- Low 6 bits are the buffer index, bits 6..15 carry the high address
    -- bits, and the size occupies the top 16. nn::fssrv::sf::Path is 0x301
    -- bytes even when the path is just "/"; a two-byte descriptor crashes
    -- a server that casts it to that fixed-size struct.
    check("the pointer descriptor carries the FULL filesystem path struct",
          word % 64 == 0 and math.floor(word / 2 ^ 16) == 0x301
          and service.FS_PATH_SIZE == 0x301)
    local buffer = ffi.string(ffi.cast("const char*",
        ffi.cast("uintptr_t", session.pages.send)), 0x301)
    check("the short path is zero-padded through the declared buffer size",
          buffer == "/" .. string.rep("\0", 0x300))
    check("the reply decodes as a 64-bit size",
          service.rd64(space.out, 0) == 0x4000)
    check("embedded NUL and overflowing paths are refused before IPC",
          not pcall(session.call_path, 321, 11, "/\0evil")
          and not pcall(session.call_path, 321, 11, string.rep("a", 0x301)))

    -- Domain filesystem requests share the same fixed-size path contract.
    kernel.reply = string.rep("\0", 32) .. "SFCO" .. string.rep("\0", 220)
    local domain_reply = assert(session.call_object(321, 1, 7, "", {path = "/"}))
    request = kernel.sent[#kernel.sent].request
    word = request:byte(9) + request:byte(10) * 256
         + request:byte(11) * 65536 + request:byte(12) * 16777216
    check("domain paths use the full-sized pointer descriptor too",
          domain_reply.result == 0 and math.floor(word / 2 ^ 16) == 0x301)
    check("domain path with an embedded NUL is refused before IPC",
          not pcall(session.call_object, 321, 1, 7, "", {path = "/\0evil"}))

    -- Receive buffers are guarded, and a service that writes past the size
    -- we declared loses its reply rather than having it believed.
    kernel.reply = reply_packet(0, {}, "")
    local ok_recv = assert(session.call(handle, 7, "", {recv_size = 0x40}))
    check("a well-behaved receive buffer returns its bytes",
          #ok_recv.recv == 0x40)

    -- THE WINDOW IS POISONED WITH THE BYTE THE CALLER NAMES.
    --
    -- A caller that wants to know how much of a window the server actually
    -- wrote fills it with a byte the data cannot be and looks for where that
    -- byte resumes. Filled with zero regardless, every such request is inert:
    -- the untouched tail reads as real zeros, so an over-read's end cannot be
    -- found and the refusals that depend on finding it never fire.
    local poisoned = assert(session.call(handle, 7, "",
                                         {recv_size = 0x40, recv_fill = 0xA5}))
    check("an untouched window comes back carrying the caller's byte",
          poisoned.recv == string.rep("\xA5", 0x40))
    local plain = assert(session.call(handle, 7, "", {recv_size = 0x10}))
    check("and a caller that names none still gets zeros",
          plain.recv == string.rep("\0", 0x10))
    check("a fill that is not one byte is refused",
          not pcall(session.call, handle, 7, "",
                    {recv_size = 0x10, recv_fill = 256}))
    ---@return nil
    kernel.writes_recv = function()
        local past = ffi.cast("uint8_t*", ffi.cast("uintptr_t", session.pages.recv))
        past[0x40 + 4] = 0xff          -- four bytes beyond the declared size
    end
    local overrun, overrun_why = session.call(handle, 7, "", {recv_size = 0x40})
    kernel.writes_recv = nil
    check("a service writing past the declared size has its reply discarded",
          overrun == nil and tostring(overrun_why):find("overrun", 1, true))

    -- A transport failure is never replayed, and says so.
    kernel.fail_send = true
    local lost, lost_why = session.call(handle, 7)
    kernel.fail_send = false
    check("an uncertain transport is reported, not retried",
          lost == nil and tostring(lost_why):find("not replayed", 1, true))

    kernel.send_result = 0xdead
    local refused_transport, transport_why = session.call(handle, 7)
    kernel.send_result = 0
    check("a refused transport reports the result code",
          refused_transport == nil
          and tostring(transport_why):find("transport refused", 1, true))

    -- Handles are closed through the kernel and then forgotten.
    check("close releases a tracked handle",
          session.close(321) == true and not session.owns(321))
    check("closing an untracked handle is a programming error",
          select(1, pcall(session.close, 321)) == false)
    local closed = session.close_all()
    check("close_all releases what is left",
          #closed.closed >= 1 and #closed.failed == 0
          and #session.tracked() == 0)

    -- An address outside the console's address space is garbage - a
    -- sign-extended value or a bad cast - and must never reach the kernel.
    service.ADDRESS_LIMIT = console_limit
    check("a descriptor address outside the address space is refused",
          select(1, pcall(service.encode, 1, "", {send = {{address = 2 ^ 40, size = 4}}})) == false
          and select(1, pcall(service.encode_pointer, 1, "", {{address = 2 ^ 40, size = 4}})) == false)
    check("and a valid one is accepted",
          select(1, pcall(service.encode, 1, "", {send = {{address = 0x80000, size = 4}}})) == true)
    -- A handle that arrived outside a tracked call - from a request a
    -- native frame executed, say - still has to be closed, so it can be
    -- handed to the session that will close it.
    do
        local owned = assert(service.open(ffi, call, info, 0x1000))
        check("a handle from elsewhere can be adopted",
              owned.adopt(0x1234) == true and owned.owns(0x1234))
        local again, again_why = owned.adopt(0x1234)
        check("adopting twice is refused rather than double-counted",
              again == nil and tostring(again_why):find("already owned", 1, true))
        local bad, bad_why = owned.adopt(0)
        check("a zero handle is not a plausible handle", bad == nil
              and tostring(bad_why):find("plausible", 1, true))
        check("a reserved handle is refused", owned.adopt(0xffff8000) == nil)
        check("a non-integer handle is refused", owned.adopt(1.5) == nil)
        local found = false
        for _, h in ipairs(owned.tracked()) do
            if h == 0x1234 then found = true end
        end
        check("an adopted handle is tracked like any other", found)
    end

    -- The SDK owns the session behind the title's save mount. Sending on
    -- it is the whole point; closing it would take the save out from under
    -- the running title.
    do
        local borrowing = assert(service.open(ffi, call, info, 0x1000))
        check("a handle can be borrowed", borrowing.borrow(0x4321) == true
              and borrowing.borrows(0x4321))
        check("a borrowed handle may be sent on", borrowing.may_send(0x4321))
        check("but it is not owned", borrowing.owns(0x4321) == false)
        local adopted, adopted_why = borrowing.adopt(0x4321)
        check("adopting a borrowed handle is refused", adopted == nil
              and tostring(adopted_why):find("borrowed", 1, true))
        local tracked = borrowing.tracked()
        local found = false
        for _, h in ipairs(tracked) do if h == 0x4321 then found = true end end
        check("a borrowed handle is not in the ledger close_all drains", not found)
        local released = borrowing.close_all()
        for _, h in ipairs(released.closed) do
            check("close_all never closes a borrowed handle", h ~= 0x4321)
        end
        ---@return boolean refused
        local function borrowing_an_owned_handle_is_refused()
            local other = assert(service.open(ffi, call, info, 0x1000))
            other.adopt(0x99)
            local ok, why = other.borrow(0x99)
            return ok == nil and tostring(why):find("already owned", 1, true) ~= nil
        end
        check("borrowing a handle already owned is refused",
              borrowing_an_owned_handle_is_refused())
    end

end
