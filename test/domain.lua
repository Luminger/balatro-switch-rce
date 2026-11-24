-- Domain sessions: the wire form, and the ledger.
--
-- The wire half runs against the same fake kernel the service tests use, so
-- the domain header, the control message type and the out-object ids are
-- checked as bytes. The ledger half is what keeps this safe to use: an
-- object id is a server-side resource, and losing track of one leaks it for
-- as long as the title runs.
---@param T table test runner
---@param H table harness
---@return nil
return function(T, H)
    local check = T.check
    local ffi = require("ffi")
    local service = require("launcher.service")
    local domain = require("launcher.domain")
    local offsets = require("launcher.offsets")

    local profile = offsets.by_id("balatro-1.0.1o")
    local sdk_off = profile.sdk
    local SPAN = 0x1a4000
    local image = ffi.new("uint8_t[?]", SPAN)
    ffi.fill(image, SPAN, 0)
    local sdk_base = tonumber(ffi.cast("uintptr_t", image))
    for _, key in ipairs(service.OFFSET_KEYS) do
        local bytes = service.unhex(offsets.signature(key)[1])
        ffi.copy(image + sdk_off[key], bytes, #bytes)
    end
    local console_limit = service.ADDRESS_LIMIT
    service.ADDRESS_LIMIT = 2 ^ 63
    local info = {sdk_base = sdk_base, off = sdk_off}

    -- A kernel that records the request and replies with what the script
    -- says, including domain out-object ids where asked for.
    local kernel = {sent = {}, reply = nil, fail = false}
    ---@param result integer
    ---@param objects integer[]
    ---@param payload string
    ---@param as_domain boolean
    ---@return string packet
    local function reply_packet(result, objects, payload, as_domain)
        local buf = {}
        for i = 1, 256 do buf[i] = 0 end
        local function u32(at, v)
            for i = 0, 3 do buf[at + i] = v % 256; v = math.floor(v / 256) end
        end
        local at = 17                      -- no handles, so the data words
        if as_domain then                  -- start at the aligned boundary
            u32(at, #objects)
            at = at + 16
        end
        for i = 1, 4 do buf[at + i - 1] = ("SFCO"):byte(i) end
        u32(at + 8, result)
        for i = 1, #payload do buf[at + 16 + i - 1] = payload:byte(i) end
        local ids_at = at + 16 + #payload
        for index, id in ipairs(objects) do u32(ids_at + (index - 1) * 4, id) end
        local out = {}
        for i = 1, 256 do out[i] = string.char(buf[i]) end
        return table.concat(out)
    end

    ---@param address integer
    ---@return function stub
    local declare = function(_, _, address)
        if address == sdk_base + sdk_off.svc_get_service then
            ---@param out table
            ---@return integer
            return function(out) out[0] = 77; return 0 end
        elseif address == sdk_base + sdk_off.svc_send_sync then
            ---@param handle integer
            ---@param page any
            ---@param size integer
            ---@return integer?
            return function(handle, page, size)
                if kernel.fail then return nil end
                kernel.sent[#kernel.sent + 1] =
                    ffi.string(ffi.cast("const char*", page), 256)
                ffi.copy(ffi.cast("void*", page), kernel.reply, 256)
                return 0
            end
        end
        ---@param handle integer
        ---@return integer
        return function(handle) return 0 end
    end
    local call = {declare = declare}

    local session = assert(service.open(ffi, call, info, 0x2000))
    local handle = assert(session.connect("fsp-srv"))
    local d = domain.new(session, handle)

    -- ------------------------------------------------------- conversion
    kernel.reply = reply_packet(0, {}, service.u64(1), false)
    local root = assert(d:convert())
    check("conversion returns the root object id", root == 1 and d.root == 1)
    local request = kernel.sent[#kernel.sent]
    check("conversion is a CONTROL message, not a request",
          request:byte(1) == service.TYPE_CONTROL)
    local again, again_why = d:convert()
    check("a session is not converted twice", again == nil
          and tostring(again_why):find("already a domain", 1, true))

    -- An id of zero means nothing addressable came back.
    local zero = domain.new(session, handle)
    kernel.reply = reply_packet(0, {}, string.rep("\0", 8), false)
    local zeroed, zero_why = zero:convert()
    check("object id zero is refused", zeroed == nil
          and tostring(zero_why):find("zero", 1, true))

    -- ------------------------------------------------- the domain header
    kernel.reply = reply_packet(0, {5}, "", true)
    local object = assert(d:open(d.root, 51, string.rep("\xaa", 8)))
    check("opening through the domain yields the returned object id",
          object == 5 and d.opened == 1 and d:count() == 1)
    request = kernel.sent[#kernel.sent]
    check("the request is a plain request carrying a domain header",
          request:byte(1) == service.TYPE_REQUEST
          and request:byte(17) == service.DOMAIN_SEND)
    check("the header names the target object",
          request:byte(21) == 1 and request:byte(22) == 0)
    -- The domain header declares the TRUE data size, not the padded one.
    check("the header declares the real payload size",
          request:byte(19) == 16 + 8)
    local sfci = request:find("SFCI", 1, true)
    check("the CMIF message follows the domain header",
          sfci == 33 and request:byte(sfci + 8) == 51)

    -- ------------------------------------------------------- the ledger
    local foreign, foreign_why = d:close(999)
    check("closing an object this domain did not open is refused",
          foreign == nil and tostring(foreign_why):find("did not open", 1, true))

    kernel.reply = reply_packet(0, {}, "", false)
    check("closing an owned object releases it",
          d:close(5) == true and d:count() == 0 and d.closed == 1)
    check("and the domain is then clean", d:clean() == true)

    -- A success that returns no object is worse than a refusal: it reads as
    -- progress and leaves nothing to close.
    kernel.reply = reply_packet(0, {}, "", true)
    local empty, empty_why = d:open(d.root, 51)
    check("a success with no object is refused and counted as doubt",
          empty == nil and tostring(empty_why):find("returned 0 objects", 1, true)
          and d.uncertain == 1 and d:clean() == false)

    -- A refused command must not be read as an object.
    kernel.reply = reply_packet(0xe02, {}, "", true)
    local refused, refused_why = d:open(d.root, 51)
    check("a refused command reports its result", refused == nil
          and tostring(refused_why):find("refused", 1, true))

    -- An uncertain close drops the id but records the doubt, because the
    -- server may still hold it.
    kernel.reply = reply_packet(0, {7}, "", true)
    local kept = assert(d:open(d.root, 51))
    kernel.fail = true
    local lost, lost_why = d:close(kept)
    kernel.fail = false
    check("an uncertain close is reported and counted, not assumed",
          lost == nil and tostring(lost_why):find("uncertain", 1, true)
          and d:count() == 0 and d:clean() == false)

    -- close_all reports every problem it met rather than the last.
    kernel.reply = reply_packet(0, {11}, "", true)
    local a = assert(d:open(d.root, 51))
    kernel.reply = reply_packet(0, {}, "", false)
    check("close_all releases what remains", d:close_all() == true
          and d:count() == 0)

    -- Duplicate ids would alias two owners onto one server object.
    kernel.reply = reply_packet(0, {21}, "", true)
    local first = assert(d:open(d.root, 51))
    kernel.reply = reply_packet(0, {21}, "", true)
    local dupe, dupe_why = d:open(d.root, 51)
    check("an id the domain already owns is refused", dupe == nil
          and tostring(dupe_why):find("unusable object id", 1, true))

    service.ADDRESS_LIMIT = console_limit
    -- A close is a wire format, not a function call, so the only thing that
    -- can catch a wrong word count is an assertion on the bytes themselves.
    -- A scripted session answers whatever it is asked and would not notice.
    do
        local packet = service.encode_close_object(0x2a)
        local words = packet:byte(5) + packet:byte(6) * 256
            + packet:byte(7) * 65536 + packet:byte(8) * 16777216
        check("a domain close declares words spanning padding and body",
              words == 8)
        check("a domain close puts its header at the sixteen-byte boundary",
              packet:byte(17) == service.DOMAIN_CLOSE)
        check("a domain close names the object it closes",
              packet:byte(21) == 0x2a and packet:byte(22) == 0
              and packet:byte(23) == 0 and packet:byte(24) == 0)
    end

end
