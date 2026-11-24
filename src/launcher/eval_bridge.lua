-- Cross-thread eval: a worker-hosted RPC server asking the MAIN thread's
-- Lua state to run a chunk.
--
-- WHAT THIS IS FOR. Main is a shared store and the orchestrator: the launcher
-- table, the
-- console and the save-commit stage records. Work does not
-- belong there - the race tooling runs in workers, and `eval` targets the
-- state serving the connection by default. This path exists for the
-- narrow case of reaching main's STATE.
--
-- IT IS STILL NOT A TIMING PATH, and the reason is main, not the
-- transport. Main's loop pumps events, runs update, may paint a whole
-- console frame, and blocks outright for the duration of any native call
-- it makes. The latency of an answer is whatever main happens to be doing.
-- The transport underneath is now fast enough to be irrelevant to that.
--
-- TRANSPORT: two launcher.cross_thread rings in shared memory, not love.thread
-- channels. A channel copies the payload, takes a lock and leaves the
-- wakeup to the scheduler; the rings move no bytes between threads at all
-- and cost a single ordering operation per batch. The rings also carry
-- large messages without special handling, which matters because an eval
-- chunk can be tens of kilobytes.
--
-- The deferred-reply design survives because main is unreliable: a parked
-- request must never stall the server that is still answering everyone
-- else. A timeout here is the "main is wedged" observation, not a bug.
local json = require("launcher.json")

local M = {}

M.DEFAULT_TIMEOUT = 15
-- A request ring sized for a chunk at the RPC request cap plus framing,
-- and a reply ring sized for results that are allowed to be larger.
M.REQUEST_CAPACITY = 128 * 1024
M.REPLY_CAPACITY = 256 * 1024

-- Status words travelling over the ring. Strings, not numbers: they end up
-- in logs and in operator-facing errors.
M.OK, M.ERROR = "ok", "error"

-- Error codes this module originates.
M.E_UNREACHABLE = 105 -- main cannot be reached at all
M.E_TIMEOUT = 106     -- main did not answer in time

-- ----------------------------------------------------------- worker side

-- What a client asked main to run. `quota` and `timeout` are absent when
-- the client did not pick one, so the defaults apply.
---@class launcher.eval_bridge.params
---@field chunk string Lua source for main to run
---@field quota number? instruction quota, 0 for unlimited
---@field timeout number? seconds before declaring main unresponsive

-- Polled by launcher.rpc until the request settles: nil while it is still
-- outstanding, the answer once it is not.
---@alias launcher.eval_bridge.poll fun(): launcher.eval_bridge.result?

---@alias launcher.eval_bridge.forward fun(params: launcher.eval_bridge.params): launcher.eval_bridge.poll?, string?

-- The two ring ends this side holds. They are the handles
-- launcher.cross_thread.producer and .consumer return, which that module
-- types as open tables; its `launcher.cross_thread.ring` is the header
-- view inside them, not these.
---@class launcher.eval_bridge.forwarder_deps
---@field requests table a cross_thread producer towards main
---@field replies table a cross_thread consumer from main
---@field clock fun(): number monotonic seconds
---@field timeout number? seconds before declaring main unresponsive

-- Build the forwarder an RPC server uses for target="main" evals.
--
-- Returns a function(params) -> poll | nil, why. The poll returns nil
-- while the request is outstanding and a JSON-RPC result table when it
-- settles, which is the contract launcher.rpc's deferred replies expect.
---@param deps launcher.eval_bridge.forwarder_deps
---@return launcher.eval_bridge.forward forward
function M.forwarder(deps)
    assert(type(deps) == "table", "eval_bridge.forwarder needs a deps table")
    local requests = assert(deps.requests, "no request ring")
    local replies = assert(deps.replies, "no reply ring")
    local clock = assert(deps.clock, "no clock")
    local default_timeout = deps.timeout or M.DEFAULT_TIMEOUT
    local seq = 0
    -- Replies that arrived for a request other than the one currently
    -- polling. Several clients can have an eval parked at once and main
    -- answers in whatever order it finishes, so a reply is ROUTED by id
    -- rather than handed to whoever happens to poll next - which would
    -- return one client's result to another.
    local inbox = {}
    -- Requests nobody is waiting for any more. Main may answer a timed-out
    -- request much later; that answer is dropped rather than accumulating
    -- in the inbox forever.
    local abandoned = {}

    -- Drain whatever main has sent, filing each reply under its id.
    ---@return nil
    local function drain()
        for _ = 1, 32 do
            local message = replies:poll()
            if not message then break end
            local value = json.decode(message)
            if type(value) == "table" and value.id then
                if abandoned[value.id] then abandoned[value.id] = nil
                else inbox[value.id] = value end
            end
        end
    end

    ---@param params launcher.eval_bridge.params
    ---@return launcher.eval_bridge.poll? poll nil when the request never left
    ---@return string? reason set only when `poll` is nil
    return function(params)
        seq = seq + 1
        local id = seq
        local timeout = params.timeout or default_timeout
        local deadline = clock() + timeout
        local payload, err = json.encode({id = id, chunk = params.chunk,
                                          quota = params.quota})
        if not payload then return nil, "cannot encode request: " .. tostring(err) end
        local ok, why = requests:send(payload)
        if not ok then
            -- A full ring means main is not draining: that is the same
            -- condition as a timeout, reported immediately instead of
            -- after the wait.
            return nil, "request ring: " .. tostring(why)
        end

        ---@type launcher.eval_bridge.result?
        local settled = nil
        ---@return launcher.eval_bridge.result? result nil while main has not answered
        return function()
            if settled then return settled end
            drain()
            local mine = inbox[id]
            if mine then
                inbox[id] = nil
                settled = M.decode(mine)
                return settled
            end
            if clock() >= deadline then
                abandoned[id] = true
                settled = {error = {code = M.E_TIMEOUT, message =
                    ("the main thread did not answer within %gs"):format(timeout),
                    data = {target = "main", eval_id = id}}}
                return settled
            end
            return nil
        end
    end
end

-- What main puts on the reply ring for one request.
---@class launcher.eval_bridge.reply
---@field id number the request id this answers
---@field status string M.OK or M.ERROR
---@field result any the chunk's value, when it ran
---@field output string? what the chunk printed
---@field code number? error code, when it did not run
---@field message string? error text, when it did not run
---@field data table? error detail, when it did not run

-- The JSON-RPC error object. It belongs to the protocol module, which is
-- what delivers it to a client, so this is a reference rather than a second
-- declaration of the same three fields.
---@alias launcher.eval_bridge.error launcher.rpc.error

-- The JSON-RPC shape launcher.rpc delivers: exactly one of the two fields
-- is set.
---@class launcher.eval_bridge.result
---@field result any set when the chunk ran
---@field error launcher.eval_bridge.error? set when it did not

-- Turn a reply into a JSON-RPC result table.
---@param message any a decoded launcher.eval_bridge.reply; anything else is malformed
---@return launcher.eval_bridge.result
function M.decode(message)
    if type(message) ~= "table" then
        return {error = {code = M.E_TIMEOUT, message = "malformed eval reply"}}
    end
    if message.status == M.OK then
        -- Exactly the shape a local eval produces, so a forwarded chunk is
        -- indistinguishable from a local one on the wire. (The server
        -- drops print() output on SUCCESS for local evals too - it only
        -- survives in the error payload. Matching that here is deliberate:
        -- the bridge must not invent a second result shape.)
        return {result = message.result}
    end
    return {error = {code = message.code or 101,
                     message = tostring(message.message or "eval failed"),
                     data = message.data}}
end

-- ------------------------------------------------------------- main side

-- Drain pending eval requests and answer them. Call once per main-thread
-- tick with a bounded budget: this runs on the thread that also draws, so
-- it must never loop until the ring is empty.
--
-- run(chunk, quota) -> ok, value, output  (the caller supplies the
-- evaluator so this module stays free of policy). On failure the value is
-- either an error table or a message to be stringified.
---@alias launcher.eval_bridge.runner fun(chunk: string, quota: number?): boolean, any, string?

-- The ring ends main holds: the mirror image of the worker's pair, so
-- `requests` consumes here and `replies` produces.
---@class launcher.eval_bridge.serve_deps
---@field requests table a cross_thread consumer of requests from workers
---@field replies table a cross_thread producer of replies towards them

---@param deps launcher.eval_bridge.serve_deps
---@param run launcher.eval_bridge.runner
---@param budget number? requests to answer this tick, 1 by default
---@return integer served requests answered by this call
function M.serve(deps, run, budget)
    local requests = assert(deps.requests, "no request ring")
    local replies = assert(deps.replies, "no reply ring")
    local served = 0
    budget = budget or 1
    while served < budget do
        local message = requests:poll()
        if not message then break end
        local value = json.decode(message)
        if type(value) == "table" and value.id then
            served = served + 1
            local ok, result, output = run(value.chunk, value.quota)
            ---@type launcher.eval_bridge.reply
            local reply
            if ok then
                reply = {id = value.id, status = M.OK,
                         result = result, output = output}
            else
                reply = {id = value.id, status = M.ERROR,
                         code = (type(result) == "table" and result.code) or 101,
                         message = (type(result) == "table" and result.message)
                                   or tostring(result),
                         data = type(result) == "table" and result.data or nil}
            end
            local encoded, err = json.encode(reply)
            if not encoded then
                encoded = json.encode({id = value.id, status = M.ERROR,
                    code = 104, message = "reply is not encodable: " .. tostring(err)})
            end
            -- stage() asserts on a string, so a second encode failure
            -- would raise inside the main thread's tick. Dropping this one
            -- reply loses an answer; raising here loses the server. This
            -- module has no logger of its own by design - it runs on the
            -- main thread inside a tick - so the drop is silent and the
            -- caller's request simply times out.
            -- Staged, not sent: the whole batch is published by the commit
            -- below, so answering several requests in one tick costs one
            -- ordering operation rather than one each.
            if encoded then replies:stage(encoded) end
        end
    end
    if served > 0 then
        replies:commit()
        requests:release()
    end
    return served
end

return M
