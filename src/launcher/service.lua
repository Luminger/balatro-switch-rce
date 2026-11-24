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
local offsets = require("launcher.offsets")

local M = {}

M.OFFSET_KEYS = { "svc_get_service", "svc_send_sync", "svc_close_handle" }

local PAGE = 4096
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
local function u32(buf, at, v)
    for i = 0, 3 do buf[at + i] = v % 256; v = math.floor(v / 256) end
end

local function write_bytes(buf, at, bytes)
    for i = 1, #bytes do buf[at + i - 1] = bytes:byte(i) end
end

-- A map-alias descriptor: the service maps our buffer into its own address
-- space. Mode is part of the ABI, not decoration.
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

local function blank_packet()
    local buf = {}
    for i = 1, 256 do buf[i] = 0 end
    return buf
end

local function finish(buf)
    local out = {}
    for i = 1, 256 do out[i] = string.char(buf[i]) end
    return table.concat(out)
end

-- Ordinary request: inline input, optional map-alias send/receive buffers,
-- optional copied handles and PID.
local function encode(command, input, opts)
    opts = opts or {}
    local copies = opts.copies or {}
    local send, receive = opts.send or {}, opts.receive or {}
    assert(#copies <= 15 and #send <= 15 and #receive <= 15, "too many descriptors")
    local special = (opts.pid == true) or #copies > 0
    local buf = blank_packet()
    u32(buf, 1, 4 + #send * 2 ^ 20 + #receive * 2 ^ 24)
    u32(buf, 5, math.ceil((32 + #input) / 4) + (special and 2 ^ 31 or 0))
    local at = 9
    if special then
        u32(buf, at, (opts.pid and 1 or 0) + #copies * 2); at = at + 4
        if opts.pid then at = at + 8 end
        for _, h in ipairs(copies) do u32(buf, at, h); at = at + 4 end
    end
    for _, spec in ipairs(send) do map_alias(buf, at, spec); at = at + 12 end
    for _, spec in ipairs(receive) do map_alias(buf, at, spec); at = at + 12 end
    at = math.floor((at - 1 + 15) / 16) * 16 + 1
    assert(at + 16 + #input - 1 <= 256, "CMIF input exceeds packet capacity")
    write_bytes(buf, at, "SFCI")
    u32(buf, at + 8, command)
    write_bytes(buf, at + 16, input)
    return finish(buf)
end

-- Request carrying POINTER (static) buffers instead of map-alias ones. The
-- filesystem path arguments use this form: GetFreeSpaceSize takes its "/"
-- as a pointer buffer, and a map-alias descriptor in its place is simply a
-- malformed request.
local function encode_pointer(command, input, buffers)
    assert(type(buffers) == "table" and #buffers >= 1 and #buffers <= 2,
           "one or two pointer buffers")
    local header = encode(command, input)
    local buf = blank_packet()
    for i = 1, 8 do buf[i] = header:byte(i) end
    u32(buf, 1, 4 + #buffers * 2 ^ 16)
    local at = 9
    for index, item in ipairs(buffers) do
        local address, size = item.address, item.size
        assert(type(address) == "number" and address >= 0
               and address < M.ADDRESS_LIMIT and address % 1 == 0,
               "bad pointer address")
        -- The size field is 16 bits wide.
        assert(type(size) == "number" and size > 0 and size <= 0x4000
               and size % 1 == 0, "bad pointer size")
        u32(buf, at, (index - 1) + size * 2 ^ 16
                     + (math.floor(address / 2 ^ 36) % 8) * 2 ^ 6
                     + (math.floor(address / 2 ^ 32) % 16) * 2 ^ 12)
        u32(buf, at + 4, address % 2 ^ 32)
        at = at + 8
    end
    at = math.floor((at - 1 + 15) / 16) * 16 + 1
    local body = header:sub(17, 32 + #input)
    assert(at + #body - 1 <= 256, "pointer packet exceeds buffer")
    write_bytes(buf, at, body)
    return finish(buf)
end

local function decode(bytes)
    assert(type(bytes) == "string" and #bytes == 256, "invalid reply size")
    local function rd32(at)
        local a, b, c, d = bytes:byte(at, at + 3)
        return a + b * 256 + c * 65536 + d * 16777216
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
    assert(at + 15 <= #bytes and bytes:sub(at, at + 3) == "SFCO",
           "missing SFCO reply")
    return {result = rd32(at + 8), copies = copies, moves = moves,
            data = bytes:sub(at + 16)}
end

M.encode, M.encode_pointer, M.decode = encode, encode_pointer, decode

-- ---------------------------------------------------------------- helpers
function M.hex(str)
    return (str:gsub(".", function(b) return ("%02x"):format(b:byte()) end))
end

function M.unhex(h)
    assert(#h % 2 == 0, "odd hex string")
    return (h:gsub("..", function(pair) return string.char(tonumber(pair, 16)) end))
end

-- Little-endian, built from a Lua number, so callers never hand-roll bytes.
function M.u64(v)
    local out = {}
    for _ = 1, 8 do out[#out + 1] = string.char(v % 256); v = math.floor(v / 256) end
    return table.concat(out)
end

function M.rd64(str, offset)
    local total = 0
    for i = 8, 1, -1 do total = total * 256 + str:byte(offset + i) end
    return total
end

-- Result codes split the way the console reports them.
function M.describe_result(r)
    return ("0x%x (module %d, description %d)")
        :format(r, r % 0x200, math.floor(r / 512) % 0x2000)
end

-- --------------------------------------------------------------- sessions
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
function M.open(ffi, call, info, recv_capacity)
    assert(ffi and call and info and info.sdk_base, "service.open needs ffi, call and info")
    local ok, why = M.available(info)
    if not ok then return nil, why end

    for _, key in ipairs(M.OFFSET_KEYS) do
        local rva = info.off[key]
        local expected = offsets.signature(key, info)
        if not (expected and expected[1]) then
            return nil, "no signature declared for " .. key
        end
        local want = M.unhex(expected[1])
        local got = ffi.string(ffi.cast("const char*",
            ffi.cast("uintptr_t", info.sdk_base + rva)), #want)
        if got ~= want then
            return nil, ("%s code differs from the profile's"):format(key)
        end
    end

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
        get_service = call.declare("uint32_t", {"void *", "void *", "uint64_t"},
                                   info.sdk_base + info.off.svc_get_service),
        send_sync = call.declare("uint32_t", {"uint32_t", "void *", "uint64_t"},
                                 info.sdk_base + info.off.svc_send_sync),
        close_handle = call.declare("uint32_t", {"uint32_t"},
                                    info.sdk_base + info.off.svc_close_handle),
    }

    local function ptr(address)
        return ffi.cast("void *", ffi.cast("uintptr_t", address))
    end

    function self.capacity() return self.recv_capacity - 2 * GUARD end

    function self.owns(handle) return self.handles[handle] == true end

    function self.tracked()
        local out = {}
        for h in pairs(self.handles) do out[#out + 1] = h end
        table.sort(out)
        return out
    end

    -- Acquire a session by service name. The handle is tracked from the
    -- moment the kernel hands it over, so it can always be closed again.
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

    local function deliver(handle, packet)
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
        local ok_decode, reply = pcall(decode, ffi.string(page, 256))
        if not ok_decode then return nil, "malformed reply: " .. tostring(reply) end
        return reply
    end

    local function adopt(reply)
        for _, h in ipairs(reply.moves) do self.handles[h] = true end
        for _, h in ipairs(reply.copies) do self.handles[h] = true end
    end

    -- Send a pre-built packet on an owned handle. The caller owns every
    -- descriptor; nothing here inspects the request.
    function self.raw(handle, packet)
        assert(self.owns(handle), "handle not owned")
        assert(type(packet) == "string" and #packet > 0 and #packet <= PAGE,
               "bad packet")
        local reply, why = deliver(handle, packet)
        if not reply then return nil, why end
        adopt(reply)
        return {result = reply.result, moves = reply.moves,
                copies = reply.copies, out = reply.data, recv = ""}
    end

    -- opts: send (string), send_mode, recv_size, recv_mode, pid, copies,
    --       close (close the handle after the call)
    function self.call(handle, command, input, opts)
        assert(self.owns(handle), "handle not owned")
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
            ffi.fill(ptr(self.pages.recv), recv_size + GUARD, 0)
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
    function self.call_path(handle, command, path, input)
        assert(type(path) == "string" and #path > 0, "path required")
        local page = ffi.cast("uint8_t*", ffi.cast("uintptr_t", self.pages.send))
        ffi.fill(page, PAGE, 0)
        ffi.copy(page, path, #path)
        return self.raw(handle, encode_pointer(command, input or "",
            {{address = self.pages.send, size = #path + 1}}))
    end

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
