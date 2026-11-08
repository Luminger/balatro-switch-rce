-- Main-thread nonblocking JSON-RPC 2.0 server. The injected socket
-- transport returns nil,"would_block" rather than blocking.
--
-- Wire: a connection opens with the magic \0BL1 (a NUL cannot begin valid
-- JSON, so no sniffing ambiguity), then 4-byte little-endian length + one
-- JSON-RPC 2.0 message per frame
-- (https://www.jsonrpc.org/specification). Replies are framed the same
-- way and the connection persists until the peer closes or the idle
-- timeout expires. Anything else on the wire is rejected at connection
-- open.
--
-- Methods: ping, eval (coroutine-isolated, instruction-quota bounded),
-- load (module cache with reload semantics), journal (per-server request
-- ring with FNV-1a digests), plus any options.dispatch extensions such
-- as attest. Spec error codes are used for protocol faults; app codes
-- 100..104 for compile/runtime/quota/size/marshalling failures.
-- Notifications (requests without id) are executed but never answered.
--
-- Multiple clients are served concurrently (bounded like the FTP
-- server): a persistent watcher connection cannot starve the driver or
-- an interactive session. self.client is kept as a mirror of the oldest
-- live client for compatibility with older callers.
local json = require("bl.json")

local M = {}

local OPENER = "JSONRPC/1\n"
local OPENER_EXPECTED = "JSONRPC/1 expected\n"
local JOURNAL_MAX = 64
local DEFAULT_QUOTA = 2e9
local DEFAULT_MAX_REQUEST = 512 * 1024
local DEFAULT_MAX_REPLY = 1024 * 1024

local function le32(n)
    return string.char(n % 256, math.floor(n / 256) % 256,
                       math.floor(n / 65536) % 256,
                       math.floor(n / 16777216) % 256)
end

local function rd32(s)
    local a, b, c, d = s:byte(1, 4)
    return a + b * 256 + c * 65536 + d * 16777216
end

-- Arithmetic-only 8-bit xor (Lua 5.1 has no bitops in the language and
-- the module must also load in worker states without the bit library).
local function xor8(a, b)
    local r, p = 0, 1
    for _ = 1, 8 do
        if a % 2 ~= b % 2 then r = r + p end
        a, b = math.floor(a / 2), math.floor(b / 2)
        p = p * 2
    end
    return r
end

local function fnv32a(s)
    local h = 2166136261
    local n = math.min(#s, 4096)
    for i = 1, n do
        h = xor8(h % 256, s:byte(i)) + math.floor(h / 256) * 256
        h = (h * 16777619) % 4294967296
    end
    return ("%04x%04x"):format(math.floor(h / 65536), h % 65536)
end

function M.new(io, listener, options)
    assert(type(io) == "table")
    options = options or {}
    local self = {io=io, listener=listener,
                  max_request=options.max_request or DEFAULT_MAX_REQUEST,
                  max_reply=options.max_reply or DEFAULT_MAX_REPLY,
                  chunk=options.chunk or 4096,
                  idle_timeout=options.idle_timeout or 20,
                  clock=options.clock or function() return love.timer.getTime() end,
                  on_event=options.on_event,
                  on_stage=options.on_stage,
                  max_clients=options.max_clients or 4,
                  dispatch=options.dispatch,
                  eval_env=options.eval_env,
                  eval_quota=options.eval_quota or DEFAULT_QUOTA,
                  clients={}, client=nil, handled=0,
                  journal={}, journal_seq=0, started_at=nil}

    local function emit(kind, detail)
        if self.on_event then pcall(self.on_event, kind, detail) end
    end

    local function sync_client_mirror()
        self.client = self.clients[1]
    end

    function self:busy()
        -- True when any connection is mid-request or mid-reply; used by the
        -- OS-relaunch gate to avoid cutting an in-flight reply.
        for _, st in ipairs(self.clients) do
            if st.state ~= "reading" then return true end
        end
        return false
    end

    -- ------------------------------------------------------------ journal
    -- Durable stage hook: requests large enough to be payload loads
    -- (>4 KiB) report their begin/end so the embedding app can commit a
    -- stage record to the save before/after the risky evaluation.
    local function stage_notify(entry, event)
        if self.on_stage and entry.staged then
            pcall(self.on_stage, entry, event)
        end
    end

    local function journal_begin(entry)
        self.journal_seq = self.journal_seq + 1
        entry.seq = self.journal_seq
        entry.state = "running"
        entry.t0 = self.clock()
        self.journal[#self.journal + 1] = entry
        if #self.journal > JOURNAL_MAX then table.remove(self.journal, 1) end
        if self.on_stage and (entry.size or 0) > 4096 then
            entry.staged = true
            pcall(self.on_stage, entry, "begin")
        end
        return entry
    end

    local function journal_end(entry, code, head)
        entry.state = "done"
        entry.code = code
        entry.t1 = self.clock()
        entry.head = head and head:sub(1, 160) or json.null
        stage_notify(entry, "end")
    end

    -- ------------------------------------------------------- JSON-RPC layer
    local function rpc_error(code, message, data)
        return {code = code, message = message, data = data}
    end

    local function respond(st, entry, obj)
        local id = obj.id
        if id == nil then id = json.null end
        local envelope = {jsonrpc = "2.0", id = id}
        if obj.error then envelope.error = obj.error
        else envelope.result = (obj.result == nil) and json.null or obj.result end
        local encoded, err = json.encode(envelope)
        if not encoded or #encoded > self.max_reply then
            -- The envelope must always be encodable and bounded; a failure
            -- here is a marshalling bug or an oversized result, reported as
            -- a plain error response either way.
            encoded = ('{"jsonrpc":"2.0","id":null,"error":{"code":103,'
                   .. '"message":"reply encoding failed or too large"}}')
        end
        journal_end(entry, obj.error and obj.error.code or 0, encoded)
        emit("reply", ("#%d %dB %s"):format(entry.seq, #encoded,
            tostring(obj.error and obj.error.code or "ok")))
        st.outbox = st.outbox .. le32(#encoded) .. encoded
    end

    local function make_env(out)
        if self.eval_env then return self.eval_env(out) end
        local env = {print = function(...)
            local parts = {}
            for i = 1, select("#", ...) do
                parts[#parts + 1] = tostring(select(i, ...))
            end
            out[#out + 1] = table.concat(parts, "\t")
        end}
        setmetatable(env, {__index = _G})
        return env
    end

    local function method_eval(params)
        params = params or {}
        if type(params.chunk) ~= "string" or #params.chunk == 0 then
            return {error = rpc_error(-32602, "params.chunk must be a non-empty string")}
        end
        local quota = params.quota
        if quota == nil then quota = self.eval_quota end
        if quota ~= 0 and (type(quota) ~= "number" or quota < 1
                           or quota % 1 ~= 0) then
            return {error = rpc_error(-32602,
                "params.quota must be a positive integer or 0 (unlimited)")}
        end
        if #params.chunk > self.max_request then
            return {error = rpc_error(103, "chunk exceeds the request cap")}
        end
        local chunk, cerr = loadstring(params.chunk, "@jsonrpc-eval")
        if not chunk then
            return {error = rpc_error(100, tostring(cerr))}
        end
        local out = {}
        local env = make_env(out)
        if setfenv then setfenv(chunk, env) end
        -- An instruction quota needs the chunk interpreted: with the JIT
        -- active, LuaJIT never fires count hooks. jit.off(chunk, true)
        -- covers the chunk and everything it defines.
        if quota ~= 0 then
            if jit and jit.off then pcall(jit.off, chunk, true) end
        end
        local co = coroutine.create(chunk)
        if quota ~= 0 then
            debug.sethook(co, function() error("eval quota exceeded", 0) end,
                          "", quota)
        end
        local ok, ret = coroutine.resume(co)
        debug.sethook(co, nil)
        if not ok then
            local message = tostring(ret)
            local code = message:find("quota exceeded", 1, true) and 102 or 101
            local tb = ""
            pcall(function() tb = debug.traceback(co, message) end)
            return {error = rpc_error(code, message,
                {traceback = tb, output = #out > 0 and table.concat(out, "\n")
                                            or json.null})}
        end
        if coroutine.status(co) ~= "dead" then
            return {error = rpc_error(101, "eval yielded; only plain chunks are supported")}
        end
        -- Validate encodability first so the envelope can never fail.
        local _, merr = json.encode(ret)
        if merr then
            return {error = rpc_error(104, tostring(merr),
                {tostring = tostring(ret),
                 output = #out > 0 and table.concat(out, "\n") or json.null})}
        end
        return {result = ret, output = #out > 0 and table.concat(out, "\n")
                                              or json.null}
    end

    local function method_load(params)
        params = params or {}
        local name, source = params.name, params.source
        if type(name) ~= "string" or not name:match("^[%w._%-]+$")
           or #name > 128 then
            return {error = rpc_error(-32602,
                "params.name must be a module-style name")}
        end
        if type(source) ~= "string" or #source == 0 then
            return {error = rpc_error(-32602, "params.source must be a non-empty string")}
        end
        if #source > self.max_request then
            return {error = rpc_error(103, "source exceeds the request cap")}
        end
        local chunk, cerr = loadstring(source, "@" .. name)
        if not chunk then return {error = rpc_error(100, tostring(cerr))} end
        -- Reload semantics: unload first, then run and register.
        package.loaded[name] = nil
        local ok, mod = pcall(chunk)
        if not ok then
            package.loaded[name] = nil
            return {error = rpc_error(101, tostring(mod))}
        end
        if mod == nil then mod = true end
        package.loaded[name] = mod
        return {result = {loaded = name, digest = fnv32a(source)}}
    end

    local function method_journal(params)
        params = params or {}
        local after = params.after_seq or 0
        if type(after) ~= "number" or after < 0 or after % 1 ~= 0 then
            return {error = rpc_error(-32602, "params.after_seq must be a non-negative integer")}
        end
        local out = {}
        for _, entry in ipairs(self.journal) do
            if entry.seq > after then out[#out + 1] = entry end
        end
        return {result = out}
    end

    local function method_ping()
        return {result = {protocol = "JSONRPC/1", seq = self.journal_seq,
                          handled = self.handled, clients = #self.clients,
                          uptime = self.clock() - (self.started_at or self.clock())}}
    end

    local BUILTINS = {ping = method_ping, eval = method_eval,
                      load = method_load, journal = method_journal}

    local function handle_jsonrpc(st, payload)
        local entry = journal_begin({method = "?", size = #payload,
                                     digest = fnv32a(payload)})
        local function reply(obj)
            respond(st, entry, obj)
        end
        emit("call", ("#%d %s %dB"):format(entry.seq,
            st.peer or "peer unknown", #payload))
        local value, derr = json.decode(payload)
        if not value then
            return reply({id = json.null,
                         error = rpc_error(-32700, "parse error: " .. tostring(derr))})
        end
        if type(value) ~= "table" then
            return reply({id = json.null,
                         error = rpc_error(-32600, "request must be an object")})
        end
        if value[1] ~= nil then
            return reply({id = json.null,
                         error = rpc_error(-32600, "batch requests are not supported")})
        end
        if value.jsonrpc ~= nil and value.jsonrpc ~= "2.0" then
            return reply({id = value.id,
                         error = rpc_error(-32600, "jsonrpc must be \"2.0\"")})
        end
        local method = value.method
        if type(method) ~= "string" then
            return reply({id = value.id,
                         error = rpc_error(-32600, "method must be a string")})
        end
        entry.method = method
        local params = value.params
        if params ~= nil and params ~= json.null and type(params) ~= "table" then
            return reply({id = value.id,
                         error = rpc_error(-32602, "params must be an object")})
        end
        if params == json.null then params = nil end
        local is_notification = value.id == nil
        local id = value.id
        local handler = BUILTINS[method]
        if not handler and self.dispatch and self.dispatch[method] then
            handler = self.dispatch[method]
        end
        if not handler then
            if not is_notification then
                reply({id = id, error = rpc_error(-32601, "method not found: " .. method)})
            end
            journal_end(entry, -32601, nil)
            return
        end
        local ok, result = pcall(handler, params)
        if not ok then
            result = {error = rpc_error(-32603, "internal error: " .. tostring(result))}
        end
        if is_notification then
            journal_end(entry, result.error and result.error.code or 0, nil)
            return
        end
        if result == nil then result = {error = rpc_error(-32603, "method returned nothing")} end
        reply({id = id, result = result.result, error = result.error})
    end

    -- Consume complete frames from the read buffer. Returns a fatal label
    -- for a connection-killing condition, nil when starved.
    local function parse_frames(st)
        while #st.buf >= 4 do
            local n = rd32(st.buf)
            if n > self.max_request then return "frame too large" end
            if #st.buf < 4 + n then return nil end
            local payload = st.buf:sub(5, 4 + n)
            st.buf = st.buf:sub(5 + n)
            handle_jsonrpc(st, payload)
        end
    end

    function self:close_client(st, reason)
        self.io.close(st.fd)
        st.closed = true
        emit("disconnect", ("%s fd=%s %s"):format(st.peer or "peer unknown",
            tostring(st.fd), reason or "done"))
    end

    -- ------------------------------------------------------ per-client step
    local function service(st)
        if self.clock() - st.last_progress > self.idle_timeout then
            -- A half-open TCP client after an AP roam can remain readable as
            -- would_block indefinitely and starve the client slots; expire
            -- connections whose bytes stop moving.
            self:close_client(st, "idle timeout")
            return "timeout"
        end
        if st.state == "reading" then
            local data, err = self.io.recv(st.fd, self.chunk)
            if data and #data > 0 then
                st.last_progress = self.clock()
                st.buf = st.buf .. data
                if not st.opener_seen then
                    if #st.buf < #OPENER then return "read" end
                    if st.buf:sub(1, #OPENER) ~= OPENER then
                        -- One readable line, then close: probing the port
                        -- with anything else learns what is listening.
                        st.outbox = st.outbox .. OPENER_EXPECTED
                        st.done_reading = true
                        st.state = "writing"
                        emit("reject", ("%s connection did not open with %s")
                            :format(st.peer or "peer unknown", "JSONRPC/1"))
                        return "bad opener"
                    end
                    st.buf = st.buf:sub(#OPENER + 1)
                    st.opener_seen = true
                end
                local fatal = parse_frames(st)
                if fatal then
                    local text = ('{"jsonrpc":"2.0","id":null,"error":'
                        .. '{"code":103,"message":"' .. fatal .. '"}}')
                    local entry = journal_begin({method = "?",
                                                 digest = fnv32a(st.buf)})
                    journal_end(entry, 103, text)
                    st.outbox = st.outbox .. le32(#text) .. text
                    st.done_reading = true
                    st.state = "writing"
                    emit("reject", ("%s %s"):format(st.peer or "peer unknown", fatal))
                    return "too-large"
                end
                if #st.outbox > 0 then st.state = "writing" end
                return "read"
            end
            if err == "would_block" then return "waiting" end
            if data == "" or err == "eof" then
                st.done_reading = true
                if #st.buf > 0 then
                    -- A truncated final frame is a protocol error, reported
                    -- before the connection closes.
                    local text = ('{"jsonrpc":"2.0","id":null,"error":'
                        .. '{"code":-32700,"message":"truncated frame"}}')
                    local entry = journal_begin({method = "?",
                                                 digest = fnv32a(st.buf)})
                    journal_end(entry, -32700, text)
                    st.outbox = st.outbox .. le32(#text) .. text
                    emit("reject", ("%s truncated frame"):format(st.peer or "peer unknown"))
                end
                if #st.outbox > 0 then st.state = "writing"
                else self:close_client(st, "reply sent") end
                return "eof"
            end
            self:close_client(st, "recv: " .. tostring(err))
            return "recv: " .. tostring(err)
        end

        if st.state == "writing" then
            if st.sent == #st.outbox then
                if st.done_reading then
                    self:close_client(st, "reply sent")
                    return "done"
                end
                st.state = "reading"
                return "drained"
            end
            local n, err = self.io.send(st.fd, st.outbox:sub(st.sent + 1))
            if not n then
                if err == "would_block" then return "waiting" end
                self:close_client(st, "send: " .. tostring(err))
                return "send: " .. tostring(err)
            end
            if n <= 0 or n % 1 ~= 0 or n > #st.outbox - st.sent then
                self:close_client(st, "invalid send count")
                return "invalid send count"
            end
            st.sent = st.sent + n
            st.last_progress = self.clock()
            if st.sent == #st.outbox then
                if st.done_reading then
                    self:close_client(st, "reply sent")
                    return "done"
                end
                st.state = "reading"
                return "drained"
            end
            return "partial-send"
        end
        return "idle"
    end

    function self:step()
        if not self.started_at then self.started_at = self.clock() end
        local result = "idle"
        for i = #self.clients, 1, -1 do
            local st = self.clients[i]
            local why = service(st)
            if why and why ~= "waiting" and why ~= "idle" then result = why end
            if st.closed then table.remove(self.clients, i) end
        end
        sync_client_mirror()
        if #self.clients < self.max_clients then
            local fd, peer_or_err = self.io.accept(self.listener)
            if fd then
                self.clients[#self.clients + 1] =
                    {fd=fd, peer=peer_or_err, buf="", outbox="", sent=0,
                     opener_seen=false, state="reading",
                     done_reading=false, last_progress=self.clock(), closed=false}
                emit("connect", ("%s fd=%s"):format(peer_or_err or "peer unknown",
                    tostring(fd)))
                sync_client_mirror()
                return "accepted"
            elseif peer_or_err ~= "would_block" then
                return "accept: " .. tostring(peer_or_err)
            end
        end
        return result
    end

    return self
end

return M
