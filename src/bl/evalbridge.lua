-- Cross-thread eval bridge: a worker-hosted RPC server asking the MAIN
-- thread's Lua state to run a chunk.
--
-- SLOW PATH BY CONSTRUCTION. Read this before using it for anything.
--
-- Main is a shared store and the orchestrator: BL, the console, the
-- relaunch gate, the save-commit stage records. It is not, and must not
-- become, a participant in anything time critical. Its loop pumps events,
-- runs update, may paint an entire console frame, and blocks outright for
-- the duration of any native call it makes. A round trip through here has
-- variable and unbounded latency.
--
-- So: cross to main for STATE, never for TIMING. The race tooling runs
-- inside a single worker and synchronises with shared memory and Horizon
-- events, not with channels and not through this module. If you find
-- yourself wanting this on a timing path, the work is in the wrong thread.
--
-- The deferred-reply design exists precisely because main is unreliable:
-- a parked request must never stall the server that is still answering
-- everyone else. A timeout here is not a failure of this module - it is
-- the observation that main is not answering, which is what an operator
-- needs to know.
--
-- Transport is love.thread channels, but nothing here requires love: the
-- channel objects are injected, so the whole protocol is exercised
-- offline against plain tables.
local M = {}

M.REQUEST_CHANNEL = "bl_eval_request"
M.RESULT_CHANNEL = "bl_eval_result"
M.DEFAULT_TIMEOUT = 15

-- Result codes travelling back over the channel. Strings, not numbers:
-- they appear in logs and in operator-facing errors.
M.OK, M.ERROR = "ok", "error"

-- ----------------------------------------------------------- worker side

-- Build the forwarder an RPC server uses for target="main" evals.
--
-- deps.request / deps.result : channel objects (push/pop/peek)
-- deps.clock                 : monotonic seconds
-- deps.timeout               : seconds before declaring main unresponsive
--
-- Returns a function(params) -> poll | nil, why. The poll returns nil
-- while the request is outstanding and a JSON-RPC result table when it
-- settles, which is the contract bl.rpc's deferred replies expect.
function M.forwarder(deps)
    assert(type(deps) == "table", "evalbridge.forwarder needs a deps table")
    local request = assert(deps.request, "no request channel")
    local result = assert(deps.result, "no result channel")
    local clock = assert(deps.clock, "no clock")
    local timeout = deps.timeout or M.DEFAULT_TIMEOUT
    local seq = 0
    -- Results for requests this worker has already given up on. Main may
    -- answer a timed-out request much later; that answer must be dropped,
    -- never handed to whichever request happens to be waiting next.
    local abandoned = {}

    return function(params)
        seq = seq + 1
        local id = seq
        local deadline = clock() + (params.timeout or timeout)
        local ok, why = pcall(function()
            request:push({id = id, chunk = params.chunk,
                          quota = params.quota})
        end)
        if not ok then return nil, "request channel: " .. tostring(why) end

        local settled = nil
        return function()
            if settled then return settled end
            while true do
                local okp, message = pcall(function() return result:pop() end)
                if not okp or message == nil then break end
                if type(message) == "table" and message.id == id then
                    settled = M.decode(message)
                    return settled
                end
                -- A late answer to a request nobody is waiting for.
                if type(message) == "table" then abandoned[message.id] = true end
            end
            if clock() >= deadline then
                abandoned[id] = true
                settled = {error = {code = 106, message =
                    ("the main thread did not answer within %gs"):format(
                        params.timeout or timeout),
                    data = {target = "main", eval_id = id}}}
                return settled
            end
            return nil
        end
    end
end

-- Turn a channel message into a JSON-RPC result table.
function M.decode(message)
    if type(message) ~= "table" then
        return {error = {code = 106, message = "malformed eval reply"}}
    end
    if message.status == M.OK then
        -- Exactly the shape a local eval produces, so a forwarded chunk is
        -- indistinguishable from a local one on the wire. (Note the server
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
-- it must never loop until the channel is empty.
--
-- run(chunk, quota) -> ok, value, output  (the caller supplies the
-- evaluator so this module stays free of policy)
function M.serve(deps, run, budget)
    local request = assert(deps.request, "no request channel")
    local result = assert(deps.result, "no result channel")
    local served = 0
    budget = budget or 1
    while served < budget do
        local okp, message = pcall(function() return request:pop() end)
        if not okp or message == nil then break end
        served = served + 1
        if type(message) == "table" and message.id then
            local ok, value, output = run(message.chunk, message.quota)
            local reply
            if ok then
                reply = {id = message.id, status = M.OK,
                         result = value, output = output}
            else
                reply = {id = message.id, status = M.ERROR,
                         code = (type(value) == "table" and value.code) or 101,
                         message = (type(value) == "table" and value.message)
                                   or tostring(value),
                         data = type(value) == "table" and value.data or nil}
            end
            pcall(function() result:push(reply) end)
        end
    end
    return served
end

return M
