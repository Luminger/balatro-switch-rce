-- nn::nifm / nn::socket adapter. Every SDK operation goes through a
-- return-capturing, <=8-GP JankFFI backend. NEVER call ffi.cast(...)(...):
-- lj_vm_ffi_call is missing from this Switch LuaJIT build, so native calls
-- go through launcher/native_call.lua (see docs/luajit-build-defects.md).
--
-- Import is inert; app.lua constructs this only on the main state after the
-- first visible frame. Bounded nonblocking poll/accept/recv/send run in the
-- update loop. Worker RNG success did not prove bsd:u thread affinity, so
-- main-state socket calls remain the only hardware-tested configuration.
local ffi_call = require("launcher.native_call")
local types = require("launcher.socket_types")
local bit = require("bit")
local M = {}

local POOL_SIZE, ALLOC_POOL, CONCURRENCY = 0x100000, 0x20000, 8
local MAX_IO = 4096
local WOULD_BLOCK = { [11] = true, [35] = true, [4] = true }

-- The bridge an adapter dispatches through: launcher.native_call's
-- gp_invoke, or a host test double with the same shape. The returned table
-- carries the raw x0 plus its int32/int64 views; it is native_call's shape
-- and the contract belongs there once that module is annotated.
---@alias launcher.socket.dispatch fun(ffi: table, victim: any, info: table, target: number, args: table): table?, string?

-- The transport launcher.rpc drives. Every call is nonblocking: "would_block"
-- is the ordinary answer, not a failure.
---@class launcher.socket.transport
---@field accept fun(listener: number): number?, string? fd and peer, or nil and a reason
---@field recv fun(fd: number, requested: number): string?, string? bytes, or nil and a reason
---@field send fun(fd: number, data: string): number?, string? bytes sent, or nil and a reason
---@field close fun(fd: any): number|boolean|nil, string?

---@param ffi table
---@param victim any the C victim object the dispatch marshals through
---@param info table resolved image: sdk_base and off
---@param dispatch? launcher.socket.dispatch defaults to the <=8-GP bridge
---@return table adapter
function M.new(ffi, victim, info, dispatch)
    assert(ffi and victim and info and info.sdk_base and info.off,
           "socket adapter needs resolved SDK and a C victim")
    dispatch = dispatch or ffi_call.gp_invoke
    local self = { ffi = ffi, info = info, dispatch = dispatch,
                   ip = nil, pool = nil, initialized = false }

    -- One SDK call by offset key, returning whatever the bridge captured.
    ---@param name string SDK offset key
    ---@param args? table up to eight GP arguments
    ---@return table? result raw/int32/int64 as the bridge returned them
    ---@return string? reason
    function self:raw(name, args)
        local off = self.info.off[name]
        if not off then return nil, "missing SDK offset " .. tostring(name) end
        if self.phase then self.phase("net:" .. name) end -- setup only, NOT per-frame IO
        return self.dispatch(self.ffi, victim, self.info,
                             self.info.sdk_base + off, args or {})
    end

    ---@param name string SDK offset key
    ---@param args? table
    ---@return number? value the call's int32 return
    ---@return string? reason
    function self:i32(name, args)
        local r, why = self:raw(name, args)
        if not r then return nil, why end
        local value = tonumber(r.int32)
        -- A cdata that will not convert must not leave as a bare nil:
        -- every caller reads nil as failure and prints the reason beside
        -- it, so a missing reason surfaces as the string "nil".
        if value == nil then return nil, "unconvertible int32 result" end
        return value
    end

    ---@param name string SDK offset key
    ---@param args? table
    ---@return number? value the call's int64 return, exactly representable
    ---@return string? reason
    function self:i64(name, args)
        local r, why = self:raw(name, args)
        if not r then return nil, why end
        local value = tonumber(r.int64)
        -- A cdata that will not convert at all must not reach math.abs,
        -- which would raise inside the socket layer rather than report.
        if value == nil then return nil, "unconvertible byte count" end
        -- Socket byte counts must be within an exactly representable range;
        -- the general caller retains raw cdata even when this wrapper cannot.
        if math.abs(value) > 9007199254740991 then return nil, "inexact byte count" end
        return value
    end

    ---@return number errno -1 when the errno call itself did not dispatch
    function self:last_error()
        local n = self:i32("sock_error", {})
        return n or -1
    end

    ---@param label string the operation that failed
    ---@param value any what it returned
    ---@return string
    local function socket_error(label, value)
        return ("%s returned %s (errno %s)"):format(label, tostring(value),
                                                      tostring(self:last_error()))
    end

    ---@return boolean? ok nil while the IP is still pending
    ---@return string? reason
    function self:refresh_ip()
        local ip_out = ffi.new("uint32_t[1]", 0)
        local ip_result, ip_why = self:i32("nifm_ip", {ip_out})
        if ip_result == nil then return nil, "nifm IP dispatch: " .. tostring(ip_why) end
        local ip_n = tonumber(ip_out[0])
        -- nil is not zero, so an unconvertible word would skip the
        -- pending branch below and be reported as the address 0.0.0.0.
        if ip_n == nil then return nil, "nifm returned an unreadable address" end
        if ip_n == 0 then
            self.ip=nil
            return nil, ("pending: IP not yet available (Result %#x)")
                :format(bit.band(ip_result, 0xffffffff))
        end
        if ip_result ~= 0 then
            return nil, ("nifm IP Result %#x despite address"):format(
                bit.band(ip_result, 0xffffffff))
        end
        self.ip = types.ipv4(ip_n)
        return true
    end

    ---@return boolean? ok
    ---@return string? reason
    function self:initialize()
        if self.initialized then return self:refresh_ip() end
        if not self.nifm_started then
            local ni, why = self:i32("nifm_init", {})
            if ni == nil then return nil, "nifm::Initialize dispatch: " .. tostring(why) end
            if ni ~= 0 then return nil, ("nifm::Initialize Result %#x"):format(bit.band(ni, 0xffffffff)) end
            self.nifm_started = true
            -- Request networking without blocking the title's frame loop.
            -- Wait-for-network is unbounded when Wi-Fi is not connected.
            local submitted, submit_why = self:raw("nifm_submit_now", {})
            if not submitted then return nil, "nifm request: " .. tostring(submit_why) end
        end
        local ready, ip_why = self:refresh_ip()
        if not ready then return nil, ip_why end

        -- The 4-argument overload avoids guessing Config's private layout.
        self.pool = ffi.new("uint8_t[?]", POOL_SIZE + 0x4000)
        local raw = tonumber(ffi.cast("uintptr_t", self.pool))
        if raw == nil then return nil, "socket pool has no readable address" end
        local aligned = raw + (0x4000 - raw % 0x4000) % 0x4000
        local si, si_why = self:i32("sock_init", {aligned, POOL_SIZE,
                                                 ALLOC_POOL, CONCURRENCY})
        if si == nil then return nil, "socket::Initialize dispatch: " .. tostring(si_why) end
        if si ~= 0 then
            return nil, ("socket::Initialize Result %#x"):format(bit.band(si, 0xffffffff))
        end
        self.initialized = true
        return true
    end

    ---@param fd number
    ---@return boolean? ok
    ---@return string? reason
    function self:nonblocking(fd)
        local flags, why = self:i32("fcntl", {fd, types.F_GETFL, 0})
        if flags == nil then return nil, why end
        if flags < 0 then return nil, socket_error("F_GETFL", flags) end
        local r, rwhy = self:i32("fcntl", {fd, types.F_SETFL,
                                          bit.bor(flags, types.O_NONBLOCK_NX)})
        if r == nil then return nil, rwhy end
        if r < 0 then return nil, socket_error("F_SETFL", r) end
        return true
    end

    ---@param fd any
    ---@return number|boolean|nil result close's Result, or false when fd is not a descriptor
    ---@return string? reason
    function self:close(fd)
        if type(fd) ~= "number" or fd < 0 then return false end
        return self:i32("close", {fd})
    end

    ---@param port number TCP port to bind
    ---@param backlog? number listen backlog, 4 by default
    ---@return number? fd the listening descriptor
    ---@return string? reason
    function self:listener(port, backlog)
        if not self.initialized then return nil, "socket service not initialized" end
        local fd, why = self:i32("socket", {types.AF_INET, types.SOCK_STREAM,
                                           types.IPPROTO_TCP})
        if fd == nil then return nil, why end
        if fd < 0 then return nil, socket_error("socket", fd) end
        ---@param msg string? why the listener could not be built
        ---@return nil
        ---@return string? reason
        local function fail(msg) self:close(fd); return nil, msg end
        local nb, nbwhy = self:nonblocking(fd)
        if not nb then return fail(nbwhy) end
        local yes = ffi.new("int[1]", 1)
        local reuse, reusewhy = self:i32("setsockopt", {fd, types.SOL_SOCKET,
                              types.SO_REUSEADDR, yes, ffi.sizeof("int")})
        if reuse == nil then return fail(reusewhy) end
        if reuse < 0 then return fail(socket_error("SO_REUSEADDR", reuse)) end
        -- A struct value is an AAPCS64 aggregate, NOT a GP pointer. Pass an
        -- array so the dispatch receives its address in x1.
        local sa = ffi.new("launcher_sockaddr[1]")
        sa[0] = types.sockaddr_in(port, 0)
        local b, bwhy = self:i32("bind", {fd, sa, ffi.sizeof(sa[0])})
        if b == nil then return fail(bwhy) end
        if b < 0 then return fail(socket_error("bind", b)) end
        local l, lwhy = self:i32("listen", {fd, backlog or 4})
        if l == nil then return fail(lwhy) end
        if l < 0 then return fail(socket_error("listen", l)) end
        return fd
    end

    -- Per-frame IO structures are retained, not reallocated. Polling three
    -- sockets per frame otherwise created cdata garbage at frame rate.
    self.pollfd = ffi.new("launcher_pollfd[1]")
    self.iobuf = ffi.new("uint8_t[?]", MAX_IO)
    self.addrbuf = ffi.new("launcher_sockaddr[1]")
    self.addrlen = ffi.new("uint32_t[1]", 16)

    ---@param fd number
    ---@param events number POLLIN or POLLOUT
    ---@return boolean? ready nil when the poll itself failed
    ---@return string? reason
    function self:ready(fd, events)
        local fds = self.pollfd
        fds[0].revents = 0
        fds[0].fd, fds[0].events = fd, events
        local count, why = self:i32("poll", {fds, 1, 0})
        if count == nil then return nil, why end
        if count < 0 then return nil, socket_error("poll", count) end
        if count == 0 then return false end
        local revents = tonumber(fds[0].revents)
        if revents == nil then return nil, "poll returned unreadable revents" end
        return bit.band(revents, bit.bor(events, types.POLLHUP, types.POLLERR)) ~= 0
    end

    -- Transport shape consumed by launcher.rpc and the eventual FTP transport:
    --   accept -> fd | nil,"would_block"; recv -> bytes | nil,error;
    --   send -> positive byte count | nil,error; close always attempts cleanup.
    ---@return launcher.socket.transport
    function self:transport()
        -- Not a transport yet: it becomes one as the calls below are
        -- attached. Claiming the finished type on the empty table asserted
        -- something untrue at that line, and the checker was right to say so.
        local io = {}
        ---@param listener number the listening descriptor
        ---@return number? fd
        ---@return string? peer the peer address, or the reason when fd is nil
        function io.accept(listener)
            local ready, why = self:ready(listener, types.POLLIN)
            if ready == nil then return nil, why end
            if not ready then return nil, "would_block" end
            local sa, n = self.addrbuf, self.addrlen
            n[0] = ffi.sizeof("launcher_sockaddr")
            local fd, err = self:i32("accept", {listener, sa, n})
            if fd == nil then return nil, err end
            if fd < 0 then
                local code = self:last_error()
                return nil, WOULD_BLOCK[code] and "would_block" or socket_error("accept", fd)
            end
            local nb, nbwhy = self:nonblocking(fd)
            if not nb then self:close(fd); return nil, nbwhy end
            -- The peer is a label, not a result: an address that will not
            -- convert leaves the connection usable and the label unknown,
            -- rather than raising inside the accept path.
            local peer = "peer unknown"
            local length = tonumber(n[0])
            local addr = tonumber(sa[0].addr)
            local hi, lo = tonumber(sa[0].port_hi), tonumber(sa[0].port_lo)
            if length and addr and hi and lo and length >= 8
               and sa[0].family == types.AF_INET then
                peer = ("%s:%d"):format(types.ipv4(addr), hi * 256 + lo)
            end
            return fd, peer
        end
        ---@param fd number
        ---@param requested number how many bytes the caller wants
        ---@return string? bytes empty string at end of stream
        ---@return string? reason "eof" accompanies the empty string
        function io.recv(fd, requested)
            local ready, why = self:ready(fd, types.POLLIN)
            if ready == nil then return nil, why end
            if not ready then return nil, "would_block" end
            local size = math.min(MAX_IO, requested)
            local buf = self.iobuf
            local n, err = self:i64("recv", {fd, buf, size, 0})
            if n == nil then return nil, err end
            if n == 0xffffffff then n = -1 end -- defensive if ABI zero-extends w0
            if n < 0 then
                local code = self:last_error()
                return nil, WOULD_BLOCK[code] and "would_block" or socket_error("recv", n)
            end
            if n == 0 then return "", "eof" end
            if n > size then return nil, "recv exceeded supplied buffer" end
            return ffi.string(buf, n)
        end
        ---@param fd number
        ---@param data string
        ---@return number? sent bytes accepted by the socket
        ---@return string? reason
        function io.send(fd, data)
            if type(data) ~= "string" then return nil, "send expects bytes" end
            if #data == 0 then return 0 end
            local ready, why = self:ready(fd, types.POLLOUT)
            if ready == nil then return nil, why end
            if not ready then return nil, "would_block" end
            local size = math.min(MAX_IO, #data)
            local buf = self.iobuf
            ffi.copy(buf, data, size)
            local n, err = self:i64("send", {fd, buf, size, 0})
            if n == nil then return nil, err end
            if n == 0xffffffff then n = -1 end -- defensive if ABI zero-extends w0
            if n < 0 then
                local code = self:last_error()
                return nil, WOULD_BLOCK[code] and "would_block" or socket_error("send", n)
            end
            if n > size then return nil, "send exceeded supplied buffer" end
            return n
        end
        ---@param fd any
        ---@return number|boolean|nil result
        ---@return string? reason
        function io.close(fd) return self:close(fd) end
        return io
    end

    return self
end

return M
