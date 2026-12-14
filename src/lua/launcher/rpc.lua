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
-- ring with FNV-1a digests), log.tail and log.subscribe, plus any
-- options.dispatch extensions such as attest. Spec error codes are used
-- for protocol faults; app codes 100..104 for compile/runtime/quota/size/
-- marshalling failures.
-- Notifications (requests without id) are executed but never answered.
--
-- THE SERVER ALSO SPEAKS FIRST, for one thing: a connection that subscribed
-- to the log is sent a `log` notification - a frame with a method and no id
-- - whenever there are new lines. No reply is expected and none may be sent.
-- That is the whole reason a follower does not poll: the state that writes
-- the log hands each line to this server (launcher.log_stream), and this
-- server is already awake in its own loop.
--
-- AN EMPTY FRAME IS A HEARTBEAT: four zero bytes, a length with nothing
-- after it. It is not a request, is not journalled and is never answered;
-- all it says is that the sender is still there. A follower answers every
-- `log` frame with one, and that is how this server tells a follower that
-- is quiet from one that is gone.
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
---@field follows boolean this connection asked for the log as it happens
---@field followed integer the number of the last log line written to it
---@field follow_sent number clock() of the last log frame, for the keepalive
---@field follow_keepalive number seconds of silence before this follower is written to anyway
---@field heard number clock() of the last byte received from the peer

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

---@param s string hashed over its first 4 KiB, matching the clients' fnv32a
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
---@field log_source? fun(budget: integer?): launcher.log_stream.line[] where new log lines come from
---@field log_backlog number? log lines the server keeps for a follower that joins, default 200
---@field log_keepalive number? seconds of silence before a follower is sent an empty log frame, default 25; a follower may ask for 1..60
---@field log_followers number? connections that may follow at once, default 2; a newer one displaces the oldest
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
                  -- Following the log: where lines come from, how many are
                  -- kept for a follower that joins late, and how long a
                  -- quiet connection goes before it is written to anyway.
                  log_source=options.log_source,
                  log_backlog=options.log_backlog or 200,
                  log_keepalive=options.log_keepalive or 25,
                  log_followers=options.log_followers or 2,
                  log_items={},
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

    -- --------------------------------------------------------- the log
    -- The server's own copy of the end of the log.
    --
    -- Kept whether or not anyone is following: it is what a follower that
    -- connects now is given for what just happened, and draining is also
    -- what keeps the publisher's queue from backing up. The publisher
    -- numbers the lines; a number missing from this mirror is a line that
    -- was dropped before this server took it, which is why what a client is
    -- sent always carries the numbers rather than a count.
    ---@return integer taken how many lines arrived this call
    local function collect_log()
        if not self.log_source then return 0 end
        local ok, lines = pcall(self.log_source, 64)
        if not (ok and type(lines) == "table") then return 0 end
        local items = self.log_items
        for _, line in ipairs(lines) do
            if type(line) == "table" and type(line.text) == "string" then
                items[#items + 1] = {seq = tonumber(line.seq) or 0, text = line.text}
            end
        end
        while #items > self.log_backlog do table.remove(items, 1) end
        return #lines
    end

    -- The held lines after number `from`, as a client is told them.
    ---@param from number? the last number the client has; nil for everything held
    ---@return table batch {first, last, lines, held}
    local function log_after(from)
        local items = self.log_items
        local last = #items > 0 and items[#items].seq or 0
        -- A position past the newest line is not from this title session:
        -- numbering starts again with each one. Answering it literally
        -- would send nothing until this session had logged that many
        -- lines, so it is read as "nothing read yet".
        if from and from > last then from = nil end
        local lines, first = {}, nil
        for _, item in ipairs(items) do
            if from == nil or item.seq > from then
                lines[#lines + 1] = item.text
                first = first or item.seq
            end
        end
        -- With nothing to send, "first" is where the next line will be: a
        -- client compares it with its own position and sees no gap.
        return {first = first or (last + 1), last = last, lines = lines,
                held = #items}
    end

    ---@param params table? {from?: number}
    ---@return launcher.rpc.outcome
    local function method_log_tail(params)
        -- A server that was given no log does not offer the methods at
        -- all: the same answer as for any other method it does not have.
        if not self.log_source then
            return {error = rpc_error(-32601, "method not found: this server has no log")}
        end
        collect_log()
        local from = params and tonumber(params.from) or nil
        return {result = log_after(from)}
    end

    -- Stop a follower from this side, and say why before closing: a
    -- client that is told nothing sees only a dropped connection.
    ---@param st launcher.rpc.session
    ---@param reason string
    ---@return nil
    local function end_follow(st, reason)
        local batch = log_after(st.followed)
        batch.lines = {}
        batch.first = batch.last + 1
        batch["end"] = reason
        local encoded = json.encode({jsonrpc = "2.0", method = "log",
                                     params = batch})
        if encoded then st.outbox = st.outbox .. le32(#encoded) .. encoded end
        st.follows = false
        st.done_reading = true
        st.state = "writing"
        emit("unfollow", ("%s %s"):format(st.peer or "peer unknown", reason))
    end

    -- Follow the log on THIS connection: the lines held now come back as the
    -- reply, and every line after them is written as a `log` notification as
    -- it happens. The connection stays usable for ordinary calls.
    ---@param st launcher.rpc.session
    ---@param params table? {from?: number, keepalive?: number}
    ---@return launcher.rpc.outcome
    local function method_log_subscribe(st, params)
        local outcome = method_log_tail(params)
        if outcome.error then return outcome end
        -- FOLLOWERS ARE BOUNDED, AND THE NEWEST WINS. A follower holds its
        -- client slot for as long as it follows, which is the point of it,
        -- so followers may not take every slot: at most log_followers of
        -- them follow, the rest always stay free for calls, and a new
        -- subscription takes the place of the oldest. A follower that has
        -- gone is found by its missing heartbeats (follower_gone), but that
        -- takes a moment, and a client coming back after a roam should not
        -- have to wait out its own ghost.
        local following = {}
        for _, other in ipairs(self.clients) do
            if other ~= st and other.follows and not other.closed then
                following[#following + 1] = other
            end
        end
        for index = 1, #following - self.log_followers + 1 do
            end_follow(following[index], "displaced by a newer follower")
        end
        -- How long this follower is left in silence before it is written to
        -- anyway. It may ask for less than the default, to learn sooner
        -- that the console is gone and to be found sooner when it is.
        local keepalive = params and tonumber(params.keepalive) or self.log_keepalive
        st.follow_keepalive = math.max(1, math.min(60, keepalive))
        st.follows = true
        st.followed = outcome.result.last
        st.follow_sent = self.clock()
        outcome.result.keepalive = st.follow_keepalive
        emit("follow", ("%s from #%d"):format(st.peer or "peer unknown",
            outcome.result.first))
        return outcome
    end

    -- Has this follower stopped answering?
    --
    -- A peer that closed its connection is seen at once, by the read that
    -- returns end-of-file. One that VANISHED - powered off, out of range,
    -- roamed to another address - closes nothing: its socket goes on
    -- accepting what is written to it until the network stack gives up
    -- retransmitting, minutes later and on the stack's schedule. So the
    -- follower is asked to prove it is there: it answers every `log` frame
    -- with a heartbeat, and it is sent a frame at least every keepalive.
    -- Two of those missed, and a margin for a slow network, is a follower
    -- that is not reading any more.
    ---@param st launcher.rpc.session
    ---@return number? silent seconds since it was last heard, when that is too long
    local function follower_gone(st)
        if not st.follows then return nil end
        local silent = self.clock() - st.heard
        if silent > 2 * st.follow_keepalive + 5 then return silent end
        return nil
    end

    ---@param st launcher.rpc.session
    ---@return launcher.rpc.outcome
    local function method_log_unsubscribe(st)
        local was = st.follows
        st.follows = false
        return {result = {following = false, was_following = was == true,
                          last = st.followed or 0}}
    end

    -- Write new lines to a follower. Called from its step, so a line reaches
    -- the wire in the same pass of the loop that took it from the log.
    ---@param st launcher.rpc.session
    ---@return boolean wrote true when a frame was queued
    local function service_follow(st)
        if not (st.follows and not st.pending) then return false end
        -- ONE FRAME IN FLIGHT. Nothing is queued while earlier bytes are
        -- still waiting for the peer: the lines stay in the server's hold
        -- and go out together in the next frame, and if they fall out of
        -- the hold first, the numbers in that frame say so. Queueing
        -- regardless would grow the outbox without bound in the one case
        -- where that cannot be afforded - a follower that stopped reading -
        -- and it is also what makes a busy log arrive in batches rather
        -- than a frame per line.
        if #st.outbox > st.sent then return false end
        local batch = log_after(st.followed)
        local quiet = self.clock() - (st.follow_sent or 0)
        if #batch.lines == 0 and quiet < st.follow_keepalive then return false end
        st.followed = batch.last
        st.follow_sent = self.clock()
        local encoded = json.encode({jsonrpc = "2.0", method = "log",
                                     params = batch})
        -- A batch that cannot be encoded is skipped, not retried: the
        -- follower's position has moved past it, so the next frame shows
        -- the gap instead of this one failing again on every pass.
        if not encoded then return false end
        st.outbox = st.outbox .. le32(#encoded) .. encoded
        if st.state == "reading" then st.state = "writing" end
        return true
    end

    local BUILTINS = {ping = method_ping, eval = method_eval,
                      load = method_load, journal = method_journal,
                      ["log.tail"] = method_log_tail}

    -- Methods that act on the connection they arrived on, which is what
    -- following is: a subscription belongs to one socket, not to the server.
    local SESSION_BUILTINS = {["log.subscribe"] = method_log_subscribe,
                              ["log.unsubscribe"] = method_log_unsubscribe}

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
        local is_notification = value.id == nil
        local id = value.id
        local handler = BUILTINS[method]
        if not handler and SESSION_BUILTINS[method] then
            local on_session = SESSION_BUILTINS[method]
            ---@param p table?
            ---@return launcher.rpc.outcome
            handler = function(p) return on_session(st, p) end
        end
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
            -- An empty frame is a heartbeat. Having been received is all it
            -- was for: no journal entry, no reply.
            if n > 0 then handle_jsonrpc(st, payload) end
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
        -- A follower is written to rather than read from, so its bytes
        -- move when the log says something - which may be minutes apart.
        -- It is therefore exempt from the idle timeout, but ONLY WHILE IT
        -- IS KEEPING UP: once bytes are waiting for it, the timeout runs
        -- from the moment they were queued, and a peer that stopped reading
        -- is closed like any other. A frame is only ever queued onto an
        -- empty outbox, so the clock below starts once per frame and is not
        -- pushed back by the lines that pile up behind it.
        local silent = follower_gone(st)
        if silent then
            -- Told why, in case it is alive after all and only stopped
            -- reading; then closed once that is written, or by the idle
            -- timeout when it cannot be.
            end_follow(st, ("nothing heard from this follower for %d s")
                :format(math.floor(silent)))
            st.last_progress = self.clock()
        end
        if service_follow(st) then st.last_progress = self.clock() end
        local keeping_up = st.follows and #st.outbox == st.sent
        if not keeping_up and self.clock() - st.last_progress > self.idle_timeout then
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
                st.heard = st.last_progress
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
                -- What was written is dropped here. It used to be kept for
                -- the life of the connection, which nobody noticed while a
                -- connection lived for one command; a follower stays for
                -- hours and would have carried every line it was ever sent.
                st.outbox, st.sent = "", 0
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
                st.outbox, st.sent = "", 0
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
        -- Before the clients, so a line published since the last pass is on
        -- the wire in this one.
        if collect_log() > 0 then result = "log" end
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
                     done_reading=false, last_progress=self.clock(), closed=false,
                     follows=false, followed=0, follow_sent=0,
                     follow_keepalive=self.log_keepalive, heard=self.clock()}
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
