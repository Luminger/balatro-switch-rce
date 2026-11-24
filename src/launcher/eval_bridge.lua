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

-- Build the forwarder an RPC server uses for target="main" evals.
--
-- deps.requests : an cross_thread producer towards main
-- deps.replies  : an cross_thread consumer from main
-- deps.clock    : monotonic seconds
-- deps.timeout  : seconds before declaring main unresponsive
--
-- Returns a function(params) -> poll | nil, why. The poll returns nil
-- while the request is outstanding and a JSON-RPC result table when it
-- settles, which is the contract launcher.rpc's deferred replies expect.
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

        local settled = nil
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

-- Turn a reply into a JSON-RPC result table.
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
-- evaluator so this module stays free of policy)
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
            -- Staged, not sent: the whole batch is published by the commit
            -- below, so answering several requests in one tick costs one
            -- ordering operation rather than one each.
            replies:stage(encoded)
        end
    end
    if served > 0 then
        replies:commit()
        requests:release()
    end
    return served
end

return M
