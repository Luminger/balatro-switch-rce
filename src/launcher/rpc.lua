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
local json = require("launcher.json")

local M = {}

local OPENER = "JSONRPC/1\n"
local OPENER_EXPECTED = "JSONRPC/1 expected\n"
local JOURNAL_MAX = 64
local DEFAULT_QUOTA = 2e9
local DEFAULT_MAX_REQUEST = 512 * 1024
local DEFAULT_MAX_REPLY = 1024 * 1024

-- One request in the server's ring, exactly as the `journal` method serves
-- it back (docs/rpc-protocol.md). An entry is recorded BEFORE the request
-- runs: journal_begin fills seq, state and t0, and the reply fields stay
-- absent while state is "running".
-- WHAT A CALLER SUPPLIES, which is not a whole record: the sequence number,
-- the state and the start time are this server's to assign, and a caller that
-- set them would be claiming facts it cannot know. Declaring the argument as
-- the finished record reported every correct call site as incomplete.
---@class launcher.rpc.journal_request
---@field method string the method name, "?" until the payload parses
---@field digest string FNV-1a of the payload
---@field size number? payload bytes, absent for a frame rejected before it was read

---@class launcher.rpc.journal_entry
---@field seq number per-server request number, 1-based and monotonic
---@field method string the method name, "?" until the payload parses
---@field digest string FNV-1a of the payload; the key a lost request settles by
---@field size number? payload bytes, absent for a frame rejected before it was read
---@field state string "running" while executing, "done" once answered
---@field t0 number clock() when the request began, on the console's clock
---@field t1 number? clock() when it finished, absent while running
---@field code number? JSON-RPC error code, 0 when it succeeded; absent while running
---@field head string|table|nil first 160 bytes of the reply, json.null when none was written
---@field staged boolean? set when the request was large enough to report stage events

-- A reply the handler could not produce in this VM: what service_pending
-- needs in order to answer once the poll settles.
---@class launcher.rpc.parked
---@field poll launcher.eval_bridge.poll nil while outstanding, the result once it settles
---@field entry launcher.rpc.journal_entry the journal entry to close when it does
---@field id any the request id to echo
---@field notification boolean set when nothing may be written back

-- One connection: its framing buffers and where the state machine stands.
-- The opener is consumed out of buf before any frame is read.
---@class launcher.rpc.session
---@field fd number connection descriptor
---@field peer string? "address:port" as the transport reported it, nil when unreadable
---@field buf string bytes received but not yet a whole frame
---@field outbox string framed bytes queued for the peer
---@field sent number bytes of outbox already written
---@field opener_seen boolean the JSONRPC/1 opener has been consumed
---@field state string "reading" or "writing"
---@field done_reading boolean close once outbox has drained
---@field last_progress number clock() of the last byte moved, for the idle timeout
---@field closed boolean the descriptor is closed; step reaps it
---@field pending launcher.rpc.parked? the deferred reply this connection awaits

---@param n integer frame length, below 2^32
---@return string bytes the length, 4 bytes little-endian
local function le32(n)
    return string.char(n % 256, math.floor(n / 256) % 256,
                       math.floor(n / 65536) % 256,
                       math.floor(n / 16777216) % 256)
end

---@param s string at least four bytes; only the first four are read
---@return number length the little-endian frame length
local function rd32(s)
    local a, b, c, d = s:byte(1, 4)
    return a + b * 256 + c * 65536 + d * 16777216
end

-- Arithmetic-only 8-bit xor (Lua 5.1 has no bitops in the language and
-- the module must also load in worker states without the bit library).
---@param a integer 0..255
---@param b integer 0..255
---@return integer r a xor b
local function xor8(a, b)
    local r, p = 0, 1
    for _ = 1, 8 do
        if a % 2 ~= b % 2 then r = r + p end
        a, b = math.floor(a / 2), math.floor(b / 2)
        p = p * 2
    end
    return r
end

---@param s string hashed over its first 4 KiB, matching launcher_rpc.fnv32a
---@return string digest eight lowercase hex digits
local function fnv32a(s)
    local h = 2166136261
    local n = math.min(#s, 4096)
    for i = 1, n do
        h = xor8(h % 256, s:byte(i)) + math.floor(h / 256) * 256
        h = (h * 16777619) % 4294967296
    end
    return ("%04x%04x"):format(math.floor(h / 65536), h % 65536)
end

-- A JSON-RPC error object: spec codes for protocol faults, 100..106 for
-- application ones (docs/rpc-protocol.md).
---@class launcher.rpc.error
---@field code number
---@field message string
---@field data any per-code detail, nil when the code carries none

-- What a method handler answers with: exactly one of result and error, or
-- pending when the answer has to come from another Lua state.
---@class launcher.rpc.outcome
---@field result any the method's value, when it succeeded
---@field error launcher.rpc.error? set when it failed
---@field output string|table|nil what the chunk printed, json.null when nothing
---@field pending launcher.eval_bridge.poll? set when the reply is deferred

-- What respond() wraps in an envelope: the id to answer plus one of
-- result and error.
---@class launcher.rpc.reply
---@field id any request id, json.null when there is none to echo
---@field result any set when the call succeeded
---@field error launcher.rpc.error? set when it failed

-- Everything environment-specific about one server. launcher.services.rpc
-- hands this table over WHOLE, so a key this module does not know is
-- carried along rather than rejected.
---@class launcher.rpc.options
---@field max_request number? request frame cap in bytes, default 512 KiB
---@field max_reply number? reply frame cap in bytes, default 1 MiB
---@field chunk number? bytes per recv, default 4096
---@field idle_timeout number? seconds without bytes before a connection expires
---@field clock? fun(): number seconds; love.timer by default
---@field on_event? fun(kind: string, detail: string) connect/call/reply/reject trace
---@field on_stage? fun(entry: launcher.rpc.journal_entry, event: string) durable stage hook
---@field max_clients number? connections served at once, default 4
---@field dispatch table<string, fun(params: table?): launcher.rpc.outcome>? methods beyond the builtins, such as attest
---@field eval_env? fun(out: string[]): table environment eval chunks run in
---@field eval_quota number? instruction quota for eval, 0 for unlimited
---@field eval_target string? "main" or "worker": which state this server runs in
---@field eval_forward launcher.eval_bridge.forward? how it reaches main, when it can

---@param io launcher.socket.transport nonblocking accept/recv/send/close
---@param listener number bound, listening RPC descriptor
---@param options? launcher.rpc.options
---@return table server step, close_client and the counters ping reports
function M.new(io, listener, options)
    assert(type(io) == "table")
    options = options or {}
    local self = {io=io, listener=listener,
                  max_request=options.max_request or DEFAULT_MAX_REQUEST,
                  max_reply=options.max_reply or DEFAULT_MAX_REPLY,
                  chunk=options.chunk or 4096,
                  idle_timeout=options.idle_timeout or 20,
                  ---@return number seconds
                  clock=options.clock or function() return love.timer.getTime() end,
                  on_event=options.on_event,
                  on_stage=options.on_stage,
                  max_clients=options.max_clients or 4,
                  dispatch=options.dispatch,
                  eval_env=options.eval_env,
                  eval_quota=options.eval_quota or DEFAULT_QUOTA,
                  -- Where this server's own Lua state lives, and how (if
                  -- at all) it can reach the main thread. A worker-hosted
                  -- server sets target="worker" and supplies a forwarder.
                  eval_target=options.eval_target or "main",
                  eval_forward=options.eval_forward,
                  clients={}, client=nil, handled=0,
                  journal={}, journal_seq=0, started_at=nil}

    ---@param kind string event class: connect, call, reply, defer, reject, ...
    ---@param detail string one line of context for the trace
    ---@return nil
    local function emit(kind, detail)
        if self.on_event then pcall(self.on_event, kind, detail) end
    end

    ---@return nil
    local function sync_client_mirror()
        self.client = self.clients[1]
    end

    -- ------------------------------------------------------------ journal
    -- Durable stage hook: requests large enough to be payload loads
    -- (>4 KiB) report their begin/end so the embedding app can commit a
    -- stage record to the save before/after the risky evaluation.
    ---@param entry launcher.rpc.journal_entry
    ---@param event string "begin" or "end"
    ---@return nil
    local function stage_notify(entry, event)
        if self.on_stage and entry.staged then
            pcall(self.on_stage, entry, event)
        end
    end

    ---@param entry launcher.rpc.journal_request what the caller knows: the
    ---       method, the payload size and its digest
    ---@return launcher.rpc.journal_entry entry the same table, now a complete
    ---        record with its sequence number, state and start time set here
    local function journal_begin(request)
        self.journal_seq = self.journal_seq + 1
        -- The request becomes the record here: the three facts only this
        -- server knows are filled in, and from this line on it IS a journal
        -- entry rather than a description of one.
        ---@type launcher.rpc.journal_entry
        local entry = {method = request.method, digest = request.digest,
                       size = request.size, seq = self.journal_seq,
                       state = "running", t0 = self.clock()}
        self.journal[#self.journal + 1] = entry
        if #self.journal > JOURNAL_MAX then table.remove(self.journal, 1) end
        if self.on_stage and (entry.size or 0) > 4096 then
            entry.staged = true
            pcall(self.on_stage, entry, "begin")
        end
        return entry
    end

    ---@param entry launcher.rpc.journal_entry
    ---@param code number JSON-RPC error code, 0 when the request succeeded
    ---@param head string? the encoded reply, nil when none was written
    ---@return nil
    -- Every request that reaches a terminal state passes through here,
    -- which is why the counter lives here: self.handled was initialised
    -- and then never incremented anywhere, so ping and attest reported 0
    -- for the life of the process - and a test asserted that zero, which
    -- locked it in.
    local function journal_end(entry, code, head)
        self.handled = self.handled + 1
        entry.state = "done"
        entry.code = code
        entry.t1 = self.clock()
        entry.head = head and head:sub(1, 160) or json.null
        stage_notify(entry, "end")
    end

    -- ------------------------------------------------------- JSON-RPC layer
    ---@param code number spec code for a protocol fault, 100..106 for an application one
    ---@param message string
    ---@param data? any per-code detail, see docs/rpc-protocol.md
    ---@return launcher.rpc.error
    local function rpc_error(code, message, data)
        return {code = code, message = message, data = data}
    end

    -- Frame one reply into the connection's outbox and close its entry.
    ---@param st launcher.rpc.session
    ---@param entry launcher.rpc.journal_entry
    ---@param obj launcher.rpc.reply
    ---@return nil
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

    ---@param out string[] collects what the chunk prints, one entry per call
    ---@return table env the globals an eval chunk sees
    local function make_env(out)
        if self.eval_env then return self.eval_env(out) end
        ---@param ... any values tostring'd and tab-joined into one line
        ---@return nil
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

    -- Which Lua state should run this chunk.
    --
    -- Default "host": the state that serves this connection. Work belongs
    -- where it runs - the race tooling lives in workers, and a worker must
    -- never reach across a thread boundary for anything on a timing path.
    --
    -- "main" is the launcher's own state: a SHARED STORE and the
    -- orchestrator (the launcher table, the console, relaunch), never a fast path. Main
    -- pumps events, runs update, may paint a whole console frame and
    -- blocks outright for the duration of any native call it makes, so a
    -- main-target round trip has variable, unbounded latency. Use it for
    -- state, never for timing.
    --
    -- An unreachable target is an error, never a silent substitution: a
    -- chunk that runs in the wrong state would read the wrong globals and
    -- quietly produce the wrong answer.
    ---@param params table decoded eval params; params.target selects the state
    ---@return string? route "local" to run it here, "forward" to send it to main
    ---@return launcher.rpc.error? reason set only when route is nil
    local function route_eval(params)
        local target = params.target
        if target == nil then target = "host" end
        if target == "host" then target = self.eval_target end
        if target ~= "main" and target ~= "worker" then
            return nil, rpc_error(-32602,
                'params.target must be "host", "main" or "worker"')
        end
        if target == self.eval_target then return "local" end
        if target == "main" and self.eval_forward then return "forward" end
        return nil, rpc_error(105, ("eval target %q is not reachable from "
            .. "this server (running in %q)"):format(target, self.eval_target))
    end

    ---@param params table? chunk, and optionally quota, target and timeout
    ---@return launcher.rpc.outcome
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
        local route, rerr = route_eval(params)
        if not route then return {error = rerr} end
        if route == "forward" then
            -- Deferred, because main answers on its own schedule and may
            -- not answer at all. The forwarder owns the deadline and
            -- reports a timeout as a normal error result; a timed-out
            -- main-target eval is the "main thread is wedged" oracle.
            local poll, ferr = self.eval_forward(params)
            if not poll then
                return {error = rpc_error(105, tostring(ferr or
                    "cannot reach the main thread"))}
            end
            return {pending = poll}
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
            ---@return nil
            debug.sethook(co, function() error("eval quota exceeded", 0) end,
                          "", quota)
        end
        local ok, ret = coroutine.resume(co)
        debug.sethook(co, nil)
        if not ok then
            local message = tostring(ret)
            local code = message:find("quota exceeded", 1, true) and 102 or 101
            local tb = ""
            ---@return nil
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

    ---@param params table? name and source of the module to compile and register
    ---@return launcher.rpc.outcome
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

    ---@param params table? after_seq, the last entry the client already has
    ---@return launcher.rpc.outcome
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

    ---@return launcher.rpc.outcome
    local function method_ping()
        return {result = {protocol = "JSONRPC/1", host = self.eval_target,
                          forwards = self.eval_forward ~= nil,
                          seq = self.journal_seq,
                          handled = self.handled, clients = #self.clients,
                          uptime = self.clock() - (self.started_at or self.clock())}}
    end

    local BUILTINS = {ping = method_ping, eval = method_eval,
                      load = method_load, journal = method_journal}

    ---@param st launcher.rpc.session
    ---@param payload string one complete frame, without its length prefix
    ---@return nil
    local function handle_jsonrpc(st, payload)
        local entry = journal_begin({method = "?", size = #payload,
                                     digest = fnv32a(payload)})
        ---@param obj launcher.rpc.reply
        ---@return nil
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
        -- Only protocol metadata reaches the console. Eval source, load
        -- bodies and returned values can carry secrets and stay in RPC.
        local safe_method = ({ping=true, eval=true, load=true,
                              journal=true, attest=true})[method]
                              and method or "unknown"
        local target = method == "eval" and
            (params and params.target == "main" and "main"
             or self.eval_target) or "-"
        emit("command", ("#%d %s target=%s %dB"):format(
            entry.seq, safe_method, target, #payload))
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
        if result ~= nil and result.pending then
            -- Deferred reply: the handler is waiting on something outside
            -- this VM. Park it on the client and keep servicing everyone
            -- else, so one slow eval cannot stall the whole server - which
            -- matters most in exactly the case this exists for, a main
            -- thread that may never answer.
            st.pending = {poll = result.pending, entry = entry, id = id,
                          notification = is_notification}
            emit("defer", ("#%d %s"):format(entry.seq, tostring(entry.method)))
            return
        end
        -- A handler that returns nothing is a protocol fault either way,
        -- but the notification branch read result.error BEFORE the check
        -- below could substitute one - so an injected method answering a
        -- notification with no value raised inside step(), which nothing
        -- above it protects.
        if result == nil then
            result = {error = rpc_error(-32603, "method returned nothing")}
        end
        if is_notification then
            journal_end(entry, result.error and result.error.code or 0, nil)
            return
        end
        reply({id = id, result = result.result, error = result.error})
    end

    -- Poll a parked reply. Returns true when it is still outstanding.
    ---@param st launcher.rpc.session
    ---@return boolean outstanding true while the parked reply has not settled
    local function service_pending(st)
        local p = st.pending
        if not p then return false end
        local ok, result = pcall(p.poll)
        if ok and result == nil then return true end   -- still working
        if not ok then
            result = {error = rpc_error(-32603, "internal error: " .. tostring(result))}
        end
        st.pending = nil
        if p.notification then
            journal_end(p.entry, result.error and result.error.code or 0, nil)
            return false
        end
        respond(st, p.entry, {id = p.id, result = result.result,
                              error = result.error})
        if #st.outbox > 0 and st.state == "reading" then st.state = "writing" end
        return false
    end

    -- Consume complete frames from the read buffer. Returns a fatal label
    -- for a connection-killing condition, nil when starved.
    ---@param st launcher.rpc.session
    ---@return string? fatal label of the fault, nil when starved or drained
    local function parse_frames(st)
        while #st.buf >= 4 do
            -- One outstanding request per connection: a parked reply must
            -- be sent before the next frame on the same socket is read.
            if st.pending then return nil end
            local n = rd32(st.buf)
            if n > self.max_request then return "frame too large" end
            if #st.buf < 4 + n then return nil end
            local payload = st.buf:sub(5, 4 + n)
            st.buf = st.buf:sub(5 + n)
            handle_jsonrpc(st, payload)
        end
    end

    ---@param st launcher.rpc.session
    ---@param reason? string recorded with the disconnect event
    ---@return nil
    function self:close_client(st, reason)
        self.io.close(st.fd)
        st.closed = true
        emit("disconnect", ("%s fd=%s %s"):format(st.peer or "peer unknown",
            tostring(st.fd), reason or "done"))
    end

    -- ------------------------------------------------------ per-client step
    ---@param st launcher.rpc.session
    ---@return string why what this client did, for step's result and the trace
    local function service(st)
        if st.pending then
            -- The server is working on this client's request, so it is not
            -- idle: refresh progress before the timeout check below.
            st.last_progress = self.clock()
            if service_pending(st) then return "pending" end
        end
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

    ---@return string result the most notable thing that happened this step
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
