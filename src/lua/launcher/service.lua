-- Horizon service calls: acquire a session, send CMIF requests on it, close
-- it. This is the transport under anything that has to ask the system a
-- question the LOVE API cannot - which users exist, what another account's
-- save holds.
--
-- A session is an owned object whose lifetime is the caller's: nothing here
-- lives in a global, so two callers cannot inherit each other's handles.
--
-- THREE RULES, each one paid for:
--
--   * A transport failure is never replayed. If sendSync itself fails, the
--     request may or may not have been delivered; retrying a save-data call
--     in that state is how you get two of something.
--   * Every handle a reply hands back is tracked, and only tracked handles
--     can be used or closed. A stray handle is a live kernel object in
--     another process's table.
--   * The receive buffer is bracketed with guard bytes that are checked
--     after every reply. A service writing past the size we declared means
--     the reply is not what we think it is, so it is discarded rather than
--     parsed.
--
-- The pointer-buffer request form matters as much as the map-alias one: the
-- filesystem path arguments are pointer buffers, and a map-alias descriptor
-- in their place is simply a malformed request that the service rejects.
--
-- The three SVC wrappers are per-image and declared by the profile. An
-- image that does not name them has no service IPC at all, rather than
-- borrowing another image's addresses.
local bytes = require("launcher.bytes")
local offsets = require("launcher.offsets")

local M = {}

M.OFFSET_KEYS = { "svc_get_service", "svc_send_sync", "svc_close_handle" }

-- HIPC message types. A plain request is 4; control messages - the ones
-- that act on the session itself rather than on the service behind it, such
-- as converting it to a domain - are 5.
M.TYPE_REQUEST, M.TYPE_CONTROL = 4, 5

-- Domain header kinds.
M.DOMAIN_SEND, M.DOMAIN_CLOSE = 1, 2
-- CmifDomainInHeader and CmifDomainOutHeader are both four words.
local DOMAIN_HEADER = 16

local PAGE = 4096
-- nn::fssrv::sf::Path is a fixed 0x301-byte object. Sending only the
-- string's length made GetFreeSpaceSize and other IFileSystem requests
-- unreadable to services that consume the declared fixed-size buffer.
local FS_PATH_SIZE = 0x301
-- A domain close body: header, object id, two reserved words.
local DOMAIN_CLOSE_BODY = 16
local MAX_INPUT = 0xC0            -- inline CMIF payload the request page holds
local MAX_SEND = 0x800
local GUARD, GUARD_BYTE = 32, 0x5c
local MAX_HANDLE = 0xffff8000

-- The console's user address space is 39 bits wide, so a descriptor address
-- above this is garbage - a sign-extended value, or a pointer from the
-- wrong cast - and must not reach the kernel. Host-side tests allocate
-- their fake pages at ordinary heap addresses, so the bound is a module
-- field rather than a literal, exactly as save_commit.lua does for its
-- mount-table pointer check.
M.ADDRESS_LIMIT = 2 ^ 39

-- ------------------------------------------------------------- CMIF wire
---@param buf integer[] packet bytes, 1-based
---@param at integer 1-based offset
---@param v integer
---@return nil
local function u32(buf, at, v)
    for i = 0, 3 do buf[at + i] = v % 256; v = math.floor(v / 256) end
end

---@param buf integer[]
---@param at integer 1-based offset
---@param bytes string
---@return nil
local function write_bytes(buf, at, bytes)
    for i = 1, #bytes do buf[at + i - 1] = bytes:byte(i) end
end

-- A map-alias descriptor: the service maps our buffer into its own address
-- space. Mode is part of the ABI, not decoration.
---@param buf integer[]
---@param at integer 1-based offset
---@param spec table {address, size, mode?}
---@return nil
local function map_alias(buf, at, spec)
    local address, size = spec.address, spec.size
    assert(type(address) == "number" and address >= 0
           and address < M.ADDRESS_LIMIT and address % 1 == 0,
           "bad descriptor address")
    assert(type(size) == "number" and size > 0 and size <= 2 ^ 36
           and size % 1 == 0, "bad descriptor size")
    local mode = spec.mode or 0
    assert(mode == 0 or mode == 1 or mode == 3, "bad descriptor mode")
    u32(buf, at, size % 2 ^ 32)
    u32(buf, at + 4, address % 2 ^ 32)
    u32(buf, at + 8, mode + math.floor(address / 2 ^ 36) * 4
                     + math.floor(size / 2 ^ 32) * 2 ^ 24
                     + (math.floor(address / 2 ^ 32) % 16) * 2 ^ 28)
end

-- A pointer ("static") descriptor: the server copies the bytes out of our
-- buffer rather than mapping it. Index is the argument's position in the
-- command's own buffer list.
---@param buf integer[]
---@param at integer 1-based offset
---@param index integer
---@param spec table {address, size}
---@return nil
local function pointer(buf, at, index, spec)
    local address, size = spec.address, spec.size
    assert(type(address) == "number" and address >= 0
           and address < M.ADDRESS_LIMIT and address % 1 == 0,
           "bad pointer address")
    -- The size field is 16 bits wide.
    assert(type(size) == "number" and size > 0 and size <= 0x4000
           and size % 1 == 0, "bad pointer size")
    assert(type(index) == "number" and index >= 0 and index <= 15,
           "a pointer index is 0..15")
    u32(buf, at, index + size * 2 ^ 16
                 + (math.floor(address / 2 ^ 36) % 8) * 2 ^ 6
                 + (math.floor(address / 2 ^ 32) % 16) * 2 ^ 12)
    u32(buf, at + 4, address % 2 ^ 32)
end

---@return integer[] buf 256 zero bytes
local function blank_packet()
    local buf = {}
    for i = 1, 256 do buf[i] = 0 end
    return buf
end

---@param buf integer[]
---@return string packet
local function finish(buf)
    local out = {}
    for i = 1, 256 do out[i] = string.char(buf[i]) end
    return table.concat(out)
end

-- Ordinary request: inline input, optional map-alias send/receive buffers,
-- optional copied handles and PID.
---@param command integer
---@param input string? inline payload after the CMIF header
---@param opts table? see M.encode
---@return string packet 4 KiB page
local function encode(command, input, opts)
    opts = opts or {}
    input = input or ""
    local copies = opts.copies or {}
    local send, receive = opts.send or {}, opts.receive or {}
    local statics = opts.statics or {}
    assert(#copies <= 15 and #send <= 15 and #receive <= 15 and #statics <= 15,
           "too many descriptors")
    local special = (opts.pid == true) or #copies > 0
    local buf = blank_packet()
    local message_type = opts.message_type or M.TYPE_REQUEST
    -- A domain request carries its own header ahead of the CMIF message,
    -- so the data word count grows by it.
    local domain = opts.object and DOMAIN_HEADER or 0
    u32(buf, 1, message_type + #statics * 2 ^ 16 + #send * 2 ^ 20
                + #receive * 2 ^ 24)
    u32(buf, 5, math.ceil((32 + domain + #input) / 4) + (special and 2 ^ 31 or 0))
    local at = 9
    if special then
        u32(buf, at, (opts.pid and 1 or 0) + #copies * 2); at = at + 4
        if opts.pid then at = at + 8 end
        for _, h in ipairs(copies) do u32(buf, at, h); at = at + 4 end
    end
    -- Pointer (static) descriptors come before the map-alias ones, which is
    -- what lets a path travel in the same request as a domain header.
    for index, spec in ipairs(statics) do
        pointer(buf, at, index - 1, spec); at = at + 8
    end
    for _, spec in ipairs(send) do map_alias(buf, at, spec); at = at + 12 end
    for _, spec in ipairs(receive) do map_alias(buf, at, spec); at = at + 12 end
    at = math.floor((at - 1 + 15) / 16) * 16 + 1
    assert(at + domain + 16 + #input - 1 <= 256, "CMIF input exceeds packet capacity")
    if opts.object then
        -- The header declares the message's TRUE data size, which is not
        -- its padded length: a server given the padded figure rejects the
        -- request.
        local data_size = 16 + (opts.data_size or #input)
        write_bytes(buf, at, string.char(M.DOMAIN_SEND, opts.in_objects or 0,
                                         data_size % 256,
                                         math.floor(data_size / 256) % 256))
        u32(buf, at + 4, opts.object)
        at = at + DOMAIN_HEADER
    end
    write_bytes(buf, at, "SFCI")
    u32(buf, at + 8, command)
    write_bytes(buf, at + 16, input)
    return finish(buf)
end

-- Closing one domain object: a request whose domain header says so and
-- which carries no CMIF message at all.
---@param object integer
---@return string packet
local function encode_close_object(object)
    local buf = blank_packet()
    u32(buf, 1, M.TYPE_REQUEST)
    -- The close carries a sixteen-byte body - the domain header, the object
    -- id, then two reserved words - sitting at the sixteen-byte boundary
    -- like any other CMIF message. The declared word count must span the
    -- padding AND that body, or the server reads the request short and
    -- closes the session instead of answering it.
    u32(buf, 5, (16 + DOMAIN_CLOSE_BODY) / 4)
    write_bytes(buf, 17, string.char(M.DOMAIN_CLOSE, 0, 0, 0))
    u32(buf, 21, object)
    return finish(buf)
end

-- Request carrying POINTER (static) buffers instead of map-alias ones. The
-- filesystem path arguments use this form: GetFreeSpaceSize takes its "/"
-- as a pointer buffer, and a map-alias descriptor in its place is simply a
-- malformed request.
---@param command integer
---@param input string
---@param buffers table[] one or two {address, size}
---@return string packet
local function encode_pointer(command, input, buffers)
    assert(type(buffers) == "table" and #buffers >= 1 and #buffers <= 2,
           "one or two pointer buffers")
    return encode(command, input or "", {statics = buffers})
end

-- Parse a reply.
--
-- A domain reply carries a four-word header before the CMIF message and
-- its out-object ids AFTER the payload, so locating them needs the payload
-- size the caller expected. Rather than guess, a domain reply with objects
-- and no declared size is refused.
---@param raw string 256 bytes
---@param domain boolean? parse a domain reply
---@param payload_size integer? expected payload bytes, for locating object ids
---@return table? reply {result, copies, moves, objects, data}
---@return string? reason
local function decode(raw, domain, payload_size)
    assert(type(raw) == "string" and #raw == 256, "invalid reply size")
    ---@param at integer 1-based offset into the reply page
    ---@return integer
    local function rd32(at)
        return bytes.rd32(raw, at - 1)
    end
    local first, second = rd32(1), rd32(5)
    local at = 9
    local copies, moves = {}, {}
    if second >= 2 ^ 31 then
        local flags = rd32(at); at = at + 4
        if flags % 2 == 1 then at = at + 8 end
        for _ = 1, math.floor(flags / 2) % 16 do
            copies[#copies + 1] = rd32(at); at = at + 4
        end
        for _ = 1, math.floor(flags / 32) % 16 do
            moves[#moves + 1] = rd32(at); at = at + 4
        end
    end
    at = at + math.floor(first / 2 ^ 16) % 16 * 8
    at = at + (math.floor(first / 2 ^ 20) % 16 + math.floor(first / 2 ^ 24) % 16
               + math.floor(first / 2 ^ 28) % 16) * 12
    at = math.floor((at - 1 + 15) / 16) * 16 + 1

    local objects, object_count = {}, 0
    if domain then
        object_count = rd32(at)
        if object_count > 64 then return nil, "implausible out-object count" end
        at = at + DOMAIN_HEADER
    end

    if at + 15 > #raw or raw:sub(at, at + 3) ~= "SFCO" then
        return nil, "missing SFCO reply"
    end
    local data_at = at + 16
    if object_count > 0 then
        if not payload_size then
            return nil, "a domain reply with objects needs the expected payload size"
        end
        local ids_at = data_at + payload_size
        if ids_at + object_count * 4 - 1 > #raw then
            return nil, "domain object ids fall outside the reply"
        end
        for index = 1, object_count do
            objects[index] = rd32(ids_at + (index - 1) * 4)
        end
    end
    return {result = rd32(at + 8), copies = copies, moves = moves,
            objects = objects, data = raw:sub(data_at)}
end

M.encode, M.encode_pointer, M.decode = encode, encode_pointer, decode
-- The caps a caller has to size its chunking against. Exported because the
-- alternative is every caller carrying a copy of a number this module
-- enforces, and a copy that drifts is a request refused for a reason the
-- caller cannot see.
M.MAX_INPUT, M.MAX_SEND, M.FS_PATH_SIZE = MAX_INPUT, MAX_SEND, FS_PATH_SIZE
M.encode_close_object = encode_close_object

-- ---------------------------------------------------------------- helpers
-- Byte and hex primitives live in launcher.bytes; they are re-exported here
-- because a caller building a request already has this module in hand.
M.hex, M.unhex = bytes.hex, bytes.unhex
M.u64, M.rd64 = bytes.u64, bytes.rd64

-- Result codes split the way the console reports them.
---@param r integer
---@return string
function M.describe_result(r)
    return ("0x%x (module %d, description %d)")
        :format(r, r % 0x200, math.floor(r / 512) % 0x2000)
end

-- --------------------------------------------------------------- sessions
---@param info table? resolved image
---@return boolean available
---@return string? reason
function M.available(info)
    for _, key in ipairs(M.OFFSET_KEYS) do
        if not (info and info.off and info.off[key]) then
            return false, ("this image declares no %s offset"):format(key)
        end
    end
    return true
end

-- Open a service-call context. `call.declare(ret, args, address)` is the
-- launcher's native-call surface; `info` is a resolved image.
--
-- recv_capacity sizes the one receive buffer. It is an argument because a
-- directory listing wants more than a space query, and a buffer that is
-- too small turns one request into hundreds.
---@param ffi table
---@param call table native-call surface with declare()
---@param info table resolved image
---@param recv_capacity integer? receive window, a whole number of pages
---@return table? session
---@return string? reason
function M.open(ffi, call, info, recv_capacity)
    assert(ffi and call and info and info.sdk_base, "service.open needs ffi, call and info")
    local ok, why = M.available(info)
    if not ok then return nil, why end

    local gated, gate_why = offsets.require(info, M.OFFSET_KEYS)
    if not gated then return nil, gate_why end

    recv_capacity = recv_capacity or 0x4000
    assert(recv_capacity > 0 and recv_capacity % PAGE == 0,
           "receive capacity must be a whole number of pages")

    -- One owned, page-aligned backing: request page, send page, then the
    -- receive window with room for its guards.
    local total = 3 * PAGE + recv_capacity + PAGE
    local backing = ffi.new("uint8_t[?]", total)
    local raw = tonumber(ffi.cast("uintptr_t", backing))
    local base = raw + (PAGE - raw % PAGE) % PAGE
    assert(base + 3 * PAGE + recv_capacity <= raw + total,
           "receive capacity does not fit its backing")

    local self = {
        ffi = ffi, info = info,
        backing = backing,                      -- anchors the pages for the GC
        pages = {msg = base, send = base + PAGE, recv = base + 2 * PAGE},
        recv_capacity = recv_capacity,
        handles = {},
        -- Handles owned elsewhere that this session may send on but must
        -- never close; see borrow().
        borrowed = {},
        get_service = call.declare("uint32_t", {"void *", "void *", "uint64_t"},
                                   info.sdk_base + info.off.svc_get_service),
        send_sync = call.declare("uint32_t", {"uint32_t", "void *", "uint64_t"},
                                 info.sdk_base + info.off.svc_send_sync),
        close_handle = call.declare("uint32_t", {"uint32_t"},
                                    info.sdk_base + info.off.svc_close_handle),
    }

    ---@param address integer
    ---@return any pointer void* at that address
    local function ptr(address)
        return ffi.cast("void *", ffi.cast("uintptr_t", address))
    end

    -- One zero-filled, fixed-size nn::fssrv::sf::Path. A short descriptor
    -- is not a short path: the server casts its whole input buffer to this
    -- struct, so even "/" must declare all 0x301 bytes. Zeroing also keeps
    -- bytes from an earlier request out of the service's address space.
    ---@param path string NUL-free UTF-8 path
    ---@return table descriptor address and the full struct size
    local function path_buffer(path)
        assert(type(path) == "string" and #path > 0 and #path < FS_PATH_SIZE
               and not path:find("\0", 1, true), "bad filesystem path")
        local page = ffi.cast("uint8_t*", ffi.cast("uintptr_t", self.pages.send))
        ffi.fill(page, FS_PATH_SIZE, 0)
        ffi.copy(page, path, #path)
        return {address = self.pages.send, size = FS_PATH_SIZE}
    end

    ---@return integer bytes the largest receive this session can take
    function self.capacity() return self.recv_capacity - 2 * GUARD end

    ---@param handle integer
    ---@return boolean
    function self.owns(handle) return self.handles[handle] == true end

    -- Sending is allowed on a handle this session owns OR borrows; closing
    -- is only ever allowed on one it owns.
    ---@param handle integer
    ---@return boolean
    function self.may_send(handle)
        return self.handles[handle] == true or self.borrowed[handle] == true
    end

    -- Use a handle this session must never close.
    --
    -- The SDK's own sessions are the case: the title's save filesystem is
    -- reachable through one, and sending on it is how a client of that
    -- exact filesystem is obtained. Closing it would take the save out
    -- from under the running title, so a borrowed handle is usable but is
    -- not in the ledger that close_all drains, and adopting it afterwards
    -- is refused.
    ---@param handle integer a handle owned by something else
    ---@return boolean? ok
    ---@return string? reason
    function self.borrow(handle)
        if type(handle) ~= "number" or handle % 1 ~= 0 or handle <= 0
           or handle >= 0xffff8000 then
            return nil, "not a plausible handle"
        end
        if self.handles[handle] then return nil, "already owned" end
        self.borrowed[handle] = true
        return true
    end

    ---@param handle integer
    ---@return boolean borrowed
    function self.borrows(handle) return self.borrowed[handle] == true end

    -- Take ownership of a handle this session did not itself receive.
    --
    -- A request executed outside the interpreter - a native frame, say -
    -- still returns its moved handles in the reply page, and nothing has
    -- tracked them. Handing them here puts them under the same discipline
    -- as every other handle, so close_all releases them and a leak becomes
    -- a reported failure rather than a kernel object held until the title
    -- dies.
    ---@param handle integer a handle from a reply this session did not parse
    ---@return boolean? ok
    ---@return string? reason
    function self.adopt(handle)
        if type(handle) ~= "number" or handle % 1 ~= 0 or handle <= 0
           or handle >= 0xffff8000 then
            return nil, "not a plausible handle"
        end
        if self.handles[handle] then return nil, "already owned" end
        if self.borrowed[handle] then
            return nil, "borrowed from another owner; adopting it would close it"
        end
        self.handles[handle] = true
        return true
    end

    ---@return integer[] handles sorted
    function self.tracked()
        local out = {}
        for h in pairs(self.handles) do out[#out + 1] = h end
        table.sort(out)
        return out
    end

    -- Acquire a session by service name. The handle is tracked from the
    -- moment the kernel hands it over, so it can always be closed again.
    ---@param name string service name, 1..8 bytes
    ---@return integer? handle
    ---@return string? reason
    function self.connect(name)
        assert(type(name) == "string" and #name > 0 and #name <= 8,
               "service names are 1..8 bytes")
        local out = ffi.new("uint32_t[1]", 0)
        local buffer = ffi.new("char[9]")
        ffi.fill(buffer, 9, 0)
        ffi.copy(buffer, name, #name)
        local r = self.get_service(out, buffer, #name)
        if r == nil then return nil, "connect uncertain (not replayed): " .. name end
        local code = tonumber(r)
        if code ~= 0 then
            return nil, ("%s refused: %s"):format(name, M.describe_result(code))
        end
        local handle = tonumber(out[0])
        if handle <= 0 or handle >= MAX_HANDLE then
            return nil, ("%s returned an invalid handle %d"):format(name, handle)
        end
        self.handles[handle] = true
        return handle
    end

    ---@param handle integer
    ---@param packet string
    ---@param domain boolean?
    ---@param payload_size integer?
    ---@return table? reply
    ---@return string? reason
    -- `bodyless` is for the one request that answers without a CMIF message
    -- at all: closing a domain object. There is no SFCO to find, so the
    -- transport's own result is the entire answer.
    ---@param handle integer
    ---@param packet string
    ---@param domain boolean?
    ---@param payload_size integer?
    ---@param bodyless boolean?
    ---@return table? reply
    ---@return string? reason
    local function deliver(handle, packet, domain, payload_size, bodyless)
        local page = ffi.cast("uint8_t*", ffi.cast("uintptr_t", self.pages.msg))
        ffi.fill(page, PAGE, 0)
        ffi.copy(page, packet, #packet)
        local r = self.send_sync(handle, ptr(self.pages.msg), PAGE)
        if r == nil then
            return nil, "transport uncertain (not replayed)"
        end
        local code = tonumber(r)
        if code ~= 0 then
            return nil, "transport refused: " .. M.describe_result(code)
        end
        if bodyless then
            return {result = 0, copies = {}, moves = {}, objects = {}, data = ""}
        end
        local ok_decode, reply, decode_why =
            pcall(decode, ffi.string(page, 256), domain, payload_size)
        if not ok_decode then return nil, "malformed reply: " .. tostring(reply) end
        if not reply then return nil, "malformed reply: " .. tostring(decode_why) end
        return reply
    end

    ---@param reply table a decoded reply
    ---@return nil
    local function adopt(reply)
        for _, h in ipairs(reply.moves) do self.handles[h] = true end
        for _, h in ipairs(reply.copies) do self.handles[h] = true end
    end

    -- Send a pre-built packet on an owned handle. The caller owns every
    -- descriptor; nothing here inspects the request.
    ---@param handle integer owned session handle
    ---@param packet string a prepared 4 KiB page
    ---@return table? reply
    ---@return string? reason
    function self.raw(handle, packet)
        assert(self.may_send(handle), "handle neither owned nor borrowed")
        assert(type(packet) == "string" and #packet > 0 and #packet <= PAGE,
               "bad packet")
        local reply, why = deliver(handle, packet)
        if not reply then return nil, why end
        adopt(reply)
        return {result = reply.result, moves = reply.moves,
                copies = reply.copies, out = reply.data, recv = ""}
    end

    -- opts: send (string), send_mode, recv_size, recv_fill, recv_mode, pid,
    --       close (close the handle after the call)
    ---@param handle integer owned session handle
    ---@param command integer
    ---@param input string? inline payload
    ---@param opts table? {send, send_mode, recv_size, recv_fill, recv_mode, pid, copies, close}
    ---@return table? reply
    ---@return string? reason
    function self.call(handle, command, input, opts)
        assert(self.may_send(handle), "handle neither owned nor borrowed")
        assert(type(command) == "number" and command >= 0 and command % 1 == 0,
               "bad command")
        input = input or ""
        assert(type(input) == "string" and #input <= MAX_INPUT,
               ("input must be at most 0x%x bytes"):format(MAX_INPUT))
        opts = opts or {}
        local send_data = opts.send or ""
        assert(type(send_data) == "string" and #send_data <= MAX_SEND,
               "send buffer too large")
        local recv_size = opts.recv_size or 0
        -- Zero unless asked otherwise, so a caller that does not care is
        -- unaffected and one that does gets what it named.
        local recv_fill = opts.recv_fill or 0
        assert(type(recv_fill) == "number" and recv_fill >= 0 and
               recv_fill <= 255 and recv_fill % 1 == 0,
               "a receive fill is one byte")
        assert(type(recv_size) == "number" and recv_size >= 0
               and recv_size <= self.capacity() and recv_size % 1 == 0,
               ("recv_size must be 0..0x%x"):format(self.capacity()))

        local packet_opts = {pid = opts.pid, copies = opts.copies}
        if #send_data > 0 then
            ffi.copy(ptr(self.pages.send), send_data, #send_data)
            packet_opts.send = {{address = self.pages.send, size = #send_data,
                                 mode = opts.send_mode or 1}}
        end
        if recv_size > 0 then
            local guard = ffi.cast("uint8_t*", ffi.cast("uintptr_t", self.pages.recv))
            for i = 1, GUARD do guard[-i] = GUARD_BYTE end
            -- POISONED WITH THE BYTE THE CALLER NAMES, not always zero.
            --
            -- A caller that wants to know how much of a window the server
            -- actually wrote fills it with a byte the data cannot be, then
            -- looks for where that byte resumes. Filling with zero regardless
            -- made every such request inert: the tail looked like real zeros,
            -- so an over-read's end could not be found and the refusals that
            -- depend on finding it could never fire.
            ffi.fill(ptr(self.pages.recv), recv_size + GUARD, recv_fill)
            for i = 0, GUARD - 1 do guard[recv_size + i] = GUARD_BYTE end
            packet_opts.receive = {{address = self.pages.recv, size = recv_size,
                                    mode = opts.recv_mode or 0}}
        end

        local reply, why = deliver(handle, encode(command, input, packet_opts))
        if not reply then return nil, why end

        local recv = ""
        if recv_size > 0 then
            local guard = ffi.cast("uint8_t*", ffi.cast("uintptr_t", self.pages.recv))
            for i = 1, GUARD do
                if guard[-i] ~= GUARD_BYTE then
                    return nil, "receive buffer underrun; reply discarded"
                end
            end
            for i = 0, GUARD - 1 do
                if guard[recv_size + i] ~= GUARD_BYTE then
                    return nil, "receive buffer overrun; reply discarded"
                end
            end
            recv = ffi.string(ffi.cast("const char*",
                ffi.cast("uintptr_t", self.pages.recv)), recv_size)
        end
        adopt(reply)
        if opts.close then
            local closed, close_why = self.close(handle)
            if not closed then return nil, close_why end
        end
        return {result = reply.result, moves = reply.moves,
                copies = reply.copies, out = reply.data, recv = recv}
    end

    -- A call whose argument is a pointer buffer, e.g. a filesystem path.
    ---@param handle integer
    ---@param command integer
    ---@param path string an absolute path, sent as a pointer buffer
    ---@param input string? inline payload ahead of the path
    ---@return table? reply
    ---@return string? reason
    function self.call_path(handle, command, path, input)
        return self.raw(handle, encode_pointer(command, input or "",
            {path_buffer(path)}))
    end

    -- A control message acts on the session itself rather than on the
    -- service behind it.
    ---@param handle integer
    ---@param command integer
    ---@param input string?
    ---@param expect_size integer? expected payload bytes
    ---@return table? reply
    ---@return string? reason
    function self.control(handle, command, input, expect_size)
        assert(self.may_send(handle), "handle neither owned nor borrowed")
        local reply, why = deliver(handle,
            encode(command, input or "", {message_type = M.TYPE_CONTROL}),
            false, expect_size)
        if not reply then return nil, why end
        adopt(reply)
        return reply
    end

    -- A request addressed to one object of a domain session.
    ---@param handle integer the domain session
    ---@param object integer object id
    ---@param command integer
    ---@param input string?
    ---@param opts table? {data_size, expect_size}
    ---@return table? reply
    ---@return string? reason
    function self.call_object(handle, object, command, input, opts)
        assert(self.may_send(handle), "handle neither owned nor borrowed")
        opts = opts or {}
        -- Filesystem commands take their path as a pointer buffer, so a
        -- domain request has to be able to carry one too.
        local statics
        if opts.path then
            statics = {path_buffer(opts.path)}
        end
        local reply, why = deliver(handle,
            encode(command, input or "", {object = object, statics = statics,
                                          data_size = opts.data_size}),
            true, opts.expect_size or 0)
        if not reply then return nil, why end
        adopt(reply)
        return reply
    end

    -- Close one object of a domain. The server sends no reply body, so only
    -- the transport's own success is meaningful.
    ---@param handle integer the domain session
    ---@param object integer
    ---@return boolean? ok
    ---@return string? reason
    function self.close_object(handle, object)
        assert(self.may_send(handle), "handle neither owned nor borrowed")
        local reply, why = deliver(handle, encode_close_object(object),
                                   false, nil, true)
        if not reply then return nil, why end
        return true
    end

    ---@param handle integer
    ---@return boolean? ok
    ---@return string? reason
    function self.close(handle)
        assert(self.handles[handle], "handle not tracked")
        local r = self.close_handle(handle)
        if r == nil then return nil, "close uncertain (not replayed)" end
        local code = tonumber(r)
        if code ~= 0 then
            return nil, "close refused: " .. M.describe_result(code)
        end
        self.handles[handle] = nil
        return true
    end

    ---@return table released {closed = integer[], failed = integer[]}
    function self.close_all()
        local closed, failed = {}, {}
        for h in pairs(self.handles) do
            if self.close(h) then closed[#closed + 1] = h
            else failed[#failed + 1] = h end
        end
        table.sort(closed); table.sort(failed)
        return {closed = closed, failed = failed}
    end

    return self
end

return M
