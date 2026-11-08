-- RPC-in-a-love.thread experiment: a second, persistent RPC server owned
-- by a worker VM, next to the untouched main RPC (:9026) and FTP.
-- GENERATED FILE - do not edit by hand; regenerate with
--   python3 tools/make_rpc_thread.py
-- Nothing here auto-loads, nothing writes the save, and the main services
-- keep running. The worker NEVER touches love.filesystem writes (worker-
-- side CommitSaveData aborts the process; evidence thread-174357).
--
-- Usage:
--   python3 rpc.py <ip> --file payloads/rpc_thread.lua     (start)
--   python3 rpc.py <ip> 'return __BL_RPC_THREAD.report()'   (status)
--   python3 rpc.py <ip> -p 9027 'return 41+1'               (legacy call)
--   python3 rpc.py <ip> -p 9027 --framed 'return 1' 'return 2' (persistent)
--   python3 rpc.py <ip> 'return __BL_RPC_THREAD.stop()'    (stop)
local stamp=require("bl.stamp")
local log=require("bl.log")
assert(BL and BL.state=="serving" and BL.info and BL.info.sdk_base
       and BL.info.off and BL.info.off.socket,"launcher not serving/resolved")
assert(stamp.compute(),"launcher changed")
do
    -- Never call methods on a previous Thread object: this port has
    -- hard-crashed once under that, and pcall does not catch native
    -- faults. Liveness is tracked via the thread-error counter instead.
    local old=rawget(_G,"__BL_RPC_THREAD")
    if old then
        local hooks=require("bl.hooks")
        local died=(hooks.thread_errors or 0)>(old.thread_errors or -1)
        assert(old.terminal or died,
            "previous worker still running: call stop() and poll report() first")
    end
end
assert(love.thread and love.thread.newThread and love.thread.getChannel,
       "love.thread unavailable in this build")

local PORT=9027
local MODS={}
for _,name in ipairs({"bl/jffi.lua","bl/ffi_call.lua",
                      "bl/socket_types.lua","bl/socket.lua"}) do
    local src=love.filesystem.read(name)
    assert(type(src)=="string" and #src>0,"cannot read "..name)
    MODS[name]=src
end
local parts={}
for k,v in pairs(BL.info.off) do
    assert(type(v)=="number","non-numeric offset: "..tostring(k))
    parts[#parts+1]=("[%q]=%d"):format(k,v)
end
local OFF_SRC="return {"..table.concat(parts,",").."}"
-- The framing-capable rpc module: newer than the deployed save's copy.
local RPC_SRC=[==[-- Main-thread nonblocking JSON-RPC 2.0 server. The injected socket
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
]==]
-- bl/json.lua is newer than the deployed save, so it cannot be read from
-- the save and does not fit in the same 32 KiB request as rpc.lua: stage 1
-- (payloads/rpc_thread_stage1.lua) leaves it in this global.
local JSON_SRC=rawget(_G,"__BL_EXP_JSON")
assert(type(JSON_SRC)=="string" and #JSON_SRC>0,
       "run payloads/rpc_thread_stage1.lua first (json codec not staged)")
local WORKER=[==[-- Worker RPC experiment: an independent LuaJIT VM owning a second RPC
-- listener. Never writes the save; all status flows back over channels.
-- Channels are process-global by name: this port's Thread:start() does not
-- forward varargs into the worker chunk, so they are looked up, not passed.
local ctl=love.thread.getChannel("blrpcx_ctl")
local status=love.thread.getChannel("blrpcx_status")
local function log(m) status:push(tostring(m)) end
local function fatal(m) log("FATAL "..tostring(m)) end
local mods,SDK,OFF_SRC,PORT={},nil,nil,nil
while true do
    local m=ctl:pop()
    if m=="go" then break
    elseif m=="module" then local n=ctl:pop() mods[n]=ctl:pop()
    elseif m=="sdk_base" then SDK=ctl:pop()
    elseif m=="off" then OFF_SRC=ctl:pop()
    elseif m=="port" then PORT=ctl:pop()
    else log("cfg-ignore "..tostring(m)) end
end
if not (SDK and OFF_SRC and PORT) then fatal("incomplete config") return end
log(("config port=%d sdk=0x%x"):format(PORT,SDK))

-- Module loading with a require shim: bl.log is stubbed so nothing in this
-- VM can append to the save, and every module comes from the channel.
package.loaded["bl.log"]={log=function()end,phase=function()end,try=function()end}
if bit and package.loaded["bit"]==nil then package.loaded["bit"]=bit end
local function loadmod(filekey,reqname)
    local src=assert(mods[filekey],"missing module source "..filekey)
    local chunk=assert(loadstring(src,"@worker/"..filekey))
    local mod=assert(chunk())
    package.loaded[reqname]=mod
    return mod
end
loadmod("bl/json.lua","bl.json")
local jffi=loadmod("bl/jffi.lua","bl.jffi")
local ffi_call=loadmod("bl/ffi_call.lua","bl.ffi_call")
loadmod("bl/socket_types.lua","bl.socket_types")
local socket=loadmod("bl/socket.lua","bl.socket")
local rpc=loadmod("bl/rpc.lua","bl.rpc")
log("phase:modules-loaded")

-- Worker states do not preload the ffi global; main gets it the same way
-- (app.lua pcall(require,"ffi")).
local ffiok,ffi=pcall(require,"ffi")
assert(ffiok and type(ffi)=="table" and ffi.cast and ffi.new,
       "no ffi module in worker state")
local victim=love.filesystem.getInfo
assert(type(victim)=="function","no worker victim function")
local info={sdk_base=SDK,off=assert(loadstring(OFF_SRC,"@worker/off"))()}
local call=ffi_call.gp_invoke

-- Bridge sanity: the ARM generic timer, read twice through this VM's own
-- bridge, must return nonzero strictly increasing values. Byte-gated to the
-- 1.0.1o SDK image (same profile as the fs-race worker code tables).
local TICK_OFF,TICK_HEX=1274432,"20e03bd5c0035fd6"
assert(TICK_OFF>=0 and TICK_OFF+8<=0x601a40,"tick offset outside sdk")
do
    local p=ffi.cast("const uint8_t*",ffi.cast("uintptr_t",SDK+TICK_OFF))
    local hex={}
    for i=0,7 do hex[#hex+1]=("%02x"):format(tonumber(p[i])) end
    assert(table.concat(hex)==TICK_HEX,"tick gadget mismatch")
end
local t1=call(ffi,victim,info,SDK+TICK_OFF,{})
local t2=call(ffi,victim,info,SDK+TICK_OFF,{})
if not (t1 and t2) then fatal("tick dispatch failed") return end
local v1,v2=tonumber(t1.raw),tonumber(t2.raw)
if not (v1 and v2 and v1>0 and v2>v1) then
    fatal(("tick not monotonic: %s %s"):format(tostring(v1),tostring(v2)))
    return
end
log(("bridge ok: tick %d < %d"):format(v1,v2))

-- Socket adapter. The process-global nifm/bsd:u state was initialized on
-- the main thread; this VM performs raw socket operations, which is the
-- previously untested bsd:u thread-affinity question.
local adapter=socket.new(ffi,victim,info,call)
adapter.initialized=true
local listener,why=adapter:listener(PORT,4)
if not listener then fatal("listener: "..tostring(why)) return end
log(("listener fd=%d port=%d (worker-thread bind)"):format(listener,PORT))
local io=adapter:transport()

local clock=(love.timer and love.timer.getTime) or os.clock
local server=rpc.new(io,listener,{clock=clock,idle_timeout=30})
_G.__WORKER={adapter=adapter,server=server,info=info,port=PORT}
log("READY worker rpc on port "..PORT.." (JSONRPC/1)")
local conns=0
while true do
    if ctl:peek()=="stop" then ctl:pop() break end
    local ev=server:step()
    if ev=="accepted" then conns=conns+1 log("conn "..conns) end
    if love.timer and love.timer.sleep then love.timer.sleep(0.01) end
end
-- Release the listener and any open client so a restart can rebind the port.
if server.client then pcall(function() io.close(server.client.fd) end) end
pcall(function() io.close(listener) end)
log("STOPPED conns="..conns)
]==]

local ctl=love.thread.getChannel("blrpcx_ctl")
local status=love.thread.getChannel("blrpcx_status")
while ctl:peek() do ctl:pop() end
while status:peek() do status:pop() end
for _,name in ipairs({"bl/jffi.lua","bl/ffi_call.lua",
                      "bl/socket_types.lua","bl/socket.lua"}) do
    ctl:push("module") ctl:push(name) ctl:push(MODS[name])
end
ctl:push("module") ctl:push("bl/json.lua") ctl:push(JSON_SRC)
ctl:push("module") ctl:push("bl/rpc.lua") ctl:push(RPC_SRC)
ctl:push("sdk_base") ctl:push(BL.info.sdk_base)
ctl:push("off") ctl:push(OFF_SRC)
ctl:push("port") ctl:push(PORT)
ctl:push("go")

local thread
local filedata=love.filesystem.newFileData(WORKER,"rpc_thread_worker.lua")
local ok,t=pcall(love.thread.newThread,filedata)
if not (ok and t) then ok,t=pcall(love.thread.newThread,WORKER) end
assert(ok and t,"newThread failed: "..tostring(t))
local exp={thread=t,ctl=ctl,status=status,port=PORT,
           thread_errors=require("bl.hooks").thread_errors or 0,terminal=false}
function exp.report()
    local lines={}
    while true do
        local ok2,m=pcall(function() return status:peek() end)
        if not ok2 or m==nil then break end
        status:pop()
        lines[#lines+1]=tostring(m)
        if tostring(m):find("STOPPED",1,true)
           or tostring(m):find("FATAL",1,true) then
            exp.terminal=true
        end
    end
    if #lines==0 then return "(no worker messages yet)" end
    return table.concat(lines,"\n")
end
function exp.stop() ctl:push("stop") return "stop requested; poll report()" end
_G.__BL_RPC_THREAD=exp
t:start()
-- Every worker status line is mirrored into bl_log as it arrives, so a
-- hard crash still leaves the last completed phase readable after reboot.
local deadline=love.timer.getTime()+5
local lines={}
while love.timer.getTime()<deadline do
    local done=false
    while true do
        local ok2,m=pcall(function() return status:peek() end)
        if not ok2 or m==nil then break end
        status:pop()
        m=tostring(m)
        lines[#lines+1]=m
        log.log("[RPCX] "..m)
        if m:find("READY",1,true) or m:find("FATAL",1,true) then done=true end
        if m:find("FATAL",1,true) or m:find("STOPPED",1,true) then
            exp.terminal=true
        end
    end
    if done then break end
    love.timer.sleep(0.05)
end
local last=(#lines>0) and table.concat(lines,"\n") or "(no worker messages)"
return ("RPC THREAD EXPERIMENT port=%d\n%s"):format(PORT,last)
