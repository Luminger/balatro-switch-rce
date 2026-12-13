-- launcher.eval_bridge: the cross-thread eval contract, over shared-memory rings.
--
-- All of this runs in a worker on hardware, so all of it is exercised here
-- against real rings in real memory - only the barrier is stubbed, since
-- there is nothing to reorder in one thread. The cases that matter are the
-- unhappy ones: a main thread that never answers, a main thread that
-- answers a request the worker already gave up on, and several clients
-- with evals parked at the same time.
---@param T table test harness
---@param H table test host
---@return nil
return function(T, H)
    local ffi = require("ffi")
    local shared_memory = require("launcher.shared_memory")
    local xt = require("launcher.cross_thread")
    local bridge = require("launcher.eval_bridge")

    ---@param capacity integer ring capacity
    ---@return table producer
    ---@return table consumer
    local function pair(capacity)
        local region = shared_memory.create(ffi, xt.OVERHEAD + capacity, "pair")
        xt.format(ffi, region, capacity)
        return assert(xt.producer(ffi, region)), assert(xt.consumer(ffi, region))
    end

    ---@param timeout number? default timeout
    ---@return table rig
    local function rig(timeout)
        local now = 0
        local req_tx, req_rx = pair(16384)
        local rep_tx, rep_rx = pair(16384)
        local fwd = bridge.forwarder({requests = req_tx, replies = rep_rx,
                                      ---@return number time
                                      clock = function() return now end,
                                      timeout = timeout or 10})
        return {forward = fwd,
                -- the main-thread end
                main = {requests = req_rx, replies = rep_tx},
                ---@param d number elapsed seconds
                ---@return nil
                advance = function(d) now = now + d end}
    end

    -- A request crosses with everything main needs to run it.
    do
        local r = rig()
        local poll = r.forward({chunk = "return 1+1", quota = 5000})
        local seen
        ---@param chunk string source
        ---@param quota integer instruction quota
        ---@return boolean success
        ---@return integer result
        ---@return string extra
        local served = bridge.serve(r.main, function(chunk, quota)
            seen = {chunk = chunk, quota = quota}
            return true, 2, "hi"
        end)
        T.check("main receives the chunk and the quota", served == 1
                and seen.chunk == "return 1+1" and seen.quota == 5000)
        local settled = poll()
        -- The same shape a local eval produces: a forwarded chunk must be
        -- indistinguishable from a local one on the wire.
        T.check("the result comes back in the local eval's shape",
                settled and settled.result == 2)
        T.check("a settled poll keeps returning the same answer",
                poll().result == 2)
    end

    T.check("a forwarded eval is unsettled until main answers",
            ---@return boolean settled only after reply
            (function()
                local r = rig()
                return r.forward({chunk = "return 1"})() == nil
            end)())

    -- Errors keep their code, so a quota overrun still reads as one.
    do
        local r = rig()
        local poll = r.forward({chunk = "loop()"})
        ---@return boolean success
        ---@return table error
        bridge.serve(r.main, function()
            return false, {code = 102, message = "eval quota exceeded",
                           data = {traceback = "tb"}}
        end)
        local settled = poll()
        T.check("an eval error crosses with its code",
                settled.error.code == 102
                and settled.error.message == "eval quota exceeded"
                and settled.error.data.traceback == "tb")
    end

    T.check("a raised error crosses as a message",
            ---@return boolean error crosses
            (function()
                local r = rig()
                local poll = r.forward({chunk = "x"})
                ---@return boolean success
                ---@return string error
                bridge.serve(r.main, function() return false, "it exploded" end)
                local s = poll()
                return s.error.code == 101
                       and tostring(s.error.message):find("exploded", 1, true) ~= nil
            end)())

    -- A result main cannot encode must fail honestly rather than silently
    -- turning into null.
    do
        local r = rig()
        ---@return boolean success
        ---@return function unencodable result
        local poll = r.forward({chunk = "return function() end"})
        ---@return boolean success
        ---@return function result
        bridge.serve(r.main, function() return true, print end)
        local settled = poll()
        T.check("an unencodable result is reported, not silently dropped",
                settled.error ~= nil and settled.error.code == 104)
    end

    -- The whole point: a main thread that never answers must not hang the
    -- worker. The timeout IS the wedge oracle.
    do
        local r = rig(10)
        local poll = r.forward({chunk = "return 1"})
        r.advance(9)
        T.check("a slow main thread is still waited on", poll() == nil)
        r.advance(2)
        local settled = poll()
        T.check("an unanswering main thread times out",
                settled and settled.error and settled.error.code == 106)
        T.check("the timeout says which target was unreachable",
                settled.error.data.target == "main")
        T.check("the timeout names the deadline it waited for",
                tostring(settled.error.message):find("10s", 1, true) ~= nil)
    end

    T.check("a per-request timeout overrides the default",
            ---@return boolean timeout override works
            (function()
                local r = rig(100)
                local poll = r.forward({chunk = "return 1", timeout = 2})
                r.advance(3)
                return poll().error.code == 106
            end)())

    -- Several clients can have an eval parked at once, and main answers in
    -- whatever order it finishes. A reply must reach ITS request.
    do
        local r = rig()
        local a = r.forward({chunk = "return 'a'"})
        local b = r.forward({chunk = "return 'b'"})
        local c = r.forward({chunk = "return 'c'"})
        -- Main answers all three in one tick, in order.
        ---@param chunk string source
        ---@return boolean success
        ---@return string? result
        local served = bridge.serve(r.main, function(chunk)
            return true, chunk:match("'(%a)'")
        end, 10)
        T.check("main can answer several requests in one tick", served == 3)
        -- Polled out of order on purpose.
        T.check("each reply reaches its own request",
                c().result == "c" and a().result == "a" and b().result == "b")
    end

    -- A late answer to an abandoned request must never be handed to
    -- another waiter.
    do
        local r = rig(5)
        local first = r.forward({chunk = "return 1"})
        r.advance(6)
        T.check("the first request times out", first().error.code == 106)
        local second = r.forward({chunk = "return 2"})
        -- Main finally answers both, oldest first.
        ---@param chunk string source
        ---@return boolean success
        ---@return string result
        bridge.serve(r.main, function(chunk)
            return true, chunk == "return 1" and "stale" or "fresh"
        end, 10)
        local settled = second()
        T.check("the live request gets its own answer, not the stale one",
                settled and settled.result == "fresh")
    end

    -- The budget keeps main's tick bounded: this runs on the thread that
    -- also draws.
    do
        local r = rig()
        for i = 1, 5 do r.forward({chunk = "return " .. i}) end
        T.check("the per-tick budget is respected",
                ---@return boolean success
                ---@return integer result
                bridge.serve(r.main, function() return true, 0 end, 2) == 2)
        T.check("the rest stay queued for the next tick",
                ---@return boolean success
                ---@return integer result
                bridge.serve(r.main, function() return true, 0 end, 10) == 3)
        T.check("an empty ring serves nothing",
                ---@return boolean success
                ---@return integer result
                bridge.serve(r.main, function() return true, 0 end) == 0)
    end

    -- A chunk far larger than any channel would want to copy.
    do
        local r = rig()
        local big = string.rep("-- padding\n", 500) .. "return 'big'"
        local poll = r.forward({chunk = big})
        local got
        ---@param chunk string source
        ---@return boolean success
        ---@return string result
        bridge.serve(r.main, function(chunk) got = chunk return true, "ok" end)
        T.check("a multi-kilobyte chunk crosses intact",
                got == big and #got > 5000)
        T.check("its answer comes back", poll().result == "ok")
    end

    -- A ring that cannot take the request reports instead of parking a
    -- request that will never be answered.
    do
        local r = rig()
        local huge = string.rep("x", 20000) -- larger than the 16 KB ring
        local poll, why = r.forward({chunk = huge})
        T.check("a request too large for the ring is refused up front",
                poll == nil and why ~= nil)
    end

    T.check("the forwarder needs both rings",
            ---@return integer time
            not pcall(bridge.forwarder, {clock = function() return 0 end}))
    T.check("a malformed reply does not become a success",
            bridge.decode("nonsense").error ~= nil)
end
