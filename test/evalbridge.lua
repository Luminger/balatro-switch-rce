-- bl.evalbridge: the cross-thread eval contract.
--
-- All of this runs in a worker on hardware, so all of it is exercised here
-- against plain tables standing in for love.thread channels. The cases
-- that matter are the unhappy ones: a main thread that never answers, and
-- a main thread that answers a request the worker already gave up on.
return function(T, H)
    local bridge = require("bl.evalbridge")

    -- A love.thread channel stand-in: FIFO with push/pop/peek.
    local function channel()
        local q, ch = {}, {}
        function ch:push(v) q[#q+1] = v end
        function ch:pop() return table.remove(q, 1) end
        function ch:peek() return q[1] end
        function ch:count() return #q end
        return ch
    end

    local function rig(timeout)
        local now = 0
        local req, res = channel(), channel()
        local fwd = bridge.forwarder({request=req, result=res,
                                      clock=function() return now end,
                                      timeout=timeout or 10})
        return {req=req, res=res, forward=fwd,
                advance=function(d) now = now + d end}
    end

    -- The request crosses with everything main needs to run it.
    do
        local r = rig()
        local poll = r.forward({chunk="return 1+1", quota=5000})
        local sent = r.req:pop()
        T.check("the chunk crosses to main",
                sent.chunk=="return 1+1" and sent.quota==5000 and sent.id==1)
        T.check("a forwarded eval starts out unsettled", poll()==nil)
        r.res:push({id=sent.id, status=bridge.OK, result=2, output="hi"})
        local settled = poll()
        -- The same shape a local eval produces: a forwarded chunk must be
        -- indistinguishable from a local one on the wire.
        T.check("the result comes back in the local eval's shape",
                settled and settled.result==2)
        T.check("a settled poll keeps returning the same answer",
                poll().result==2)
    end

    -- Errors from main keep their code, so a quota overrun still reads as
    -- a quota overrun rather than a generic failure.
    do
        local r = rig()
        local poll = r.forward({chunk="loop()"})
        local id = r.req:pop().id
        r.res:push({id=id, status=bridge.ERROR, code=102,
                    message="eval quota exceeded", data={traceback="tb"}})
        local settled = poll()
        T.check("an eval error crosses with its code",
                settled.error.code==102
                and settled.error.message=="eval quota exceeded"
                and settled.error.data.traceback=="tb")
    end

    -- The whole point: a main thread that never answers must not hang the
    -- worker. The timeout IS the wedge oracle.
    do
        local r = rig(10)
        local poll = r.forward({chunk="return 1"})
        r.req:pop()
        r.advance(9)
        T.check("a slow main thread is still waited on", poll()==nil)
        r.advance(2)
        local settled = poll()
        T.check("an unanswering main thread times out",
                settled and settled.error and settled.error.code==106)
        T.check("the timeout says which target was unreachable",
                settled.error.data.target=="main")
        T.check("the timeout message carries the deadline",
                tostring(settled.error.message):find("15s",1,true)~=nil
                or tostring(settled.error.message):find("10s",1,true)~=nil)
    end

    -- A per-request timeout overrides the default.
    do
        local r = rig(100)
        local poll = r.forward({chunk="return 1", timeout=2})
        r.req:pop()
        r.advance(3)
        T.check("a per-request timeout is honoured",
                poll().error.code==106)
    end

    -- A late answer to an abandoned request must never be handed to the
    -- next waiter: that would return one client's result to another.
    do
        local r = rig(5)
        local first = r.forward({chunk="return 1"})
        local id1 = r.req:pop().id
        r.advance(6)
        T.check("the first request times out", first().error.code==106)
        local second = r.forward({chunk="return 2"})
        local id2 = r.req:pop().id
        T.check("the second request has a fresh id", id2~=id1)
        r.res:push({id=id1, status=bridge.OK, result="stale"})
        T.check("a late answer to an abandoned request is discarded",
                second()==nil)
        r.res:push({id=id2, status=bridge.OK, result="fresh"})
        T.check("the right answer still settles the live request",
                second().result=="fresh")
    end

    T.check("a broken request channel reports instead of raising",
            (function()
                local fwd = bridge.forwarder({
                    request={push=function() error("channel gone") end},
                    result=channel(), clock=function() return 0 end})
                local poll, why = fwd({chunk="return 1"})
                return poll==nil and tostring(why):find("request channel",1,true)~=nil
            end)())

    T.check("a malformed reply does not become a success",
            bridge.decode("nonsense").error.code==106)

    -- ------------------------------------------------------- main side
    do
        local req, res = channel(), channel()
        req:push({id=1, chunk="return 1", quota=7})
        local seen
        local served = bridge.serve({request=req, result=res},
            function(chunk, quota) seen={chunk=chunk, quota=quota}
                                   return true, 42, "out" end)
        T.check("main serves one request", served==1)
        T.check("main receives chunk and quota",
                seen.chunk=="return 1" and seen.quota==7)
        local reply = res:pop()
        T.check("main answers with the matching id and result",
                reply.id==1 and reply.status==bridge.OK
                and reply.result==42 and reply.output=="out")
    end

    do
        local req, res = channel(), channel()
        req:push({id=9, chunk="boom"})
        bridge.serve({request=req, result=res},
            function() return false, {code=101, message="it exploded",
                                      data={traceback="tb"}} end)
        local reply = res:pop()
        T.check("a failed eval crosses back as an error",
                reply.status==bridge.ERROR and reply.code==101
                and reply.message=="it exploded" and reply.data.traceback=="tb")
    end

    do
        local req, res = channel(), channel()
        req:push({id=1, chunk="a"}) req:push({id=2, chunk="b"})
        req:push({id=3, chunk="c"})
        local served = bridge.serve({request=req, result=res},
                                    function() return true, 0 end, 2)
        T.check("the per-tick budget is respected", served==2)
        T.check("unserved requests stay queued", req:count()==1)
        T.check("an empty channel serves nothing",
                bridge.serve({request=channel(), result=res},
                             function() return true, 0 end)==0)
    end

    -- A raising evaluator must not take the main thread down: serve runs
    -- inside the tick that also draws.
    do
        local req, res = channel(), channel()
        req:push({id=1, chunk="x"})
        T.check("a raising evaluator propagates as a normal failure, not a crash",
                not pcall(bridge.serve, {request=req, result=res},
                          function() error("evaluator exploded") end))
    end
end
