-- launcher.log_stream and the server's side of following the log.
--
-- The point of the whole path is that nobody asks whether there is
-- something new: every state hands over each line it logs, and the state
-- that serves RPC writes it out in the same pass of its loop. What has to
-- hold is that this does not depend on the main thread, that it loses
-- nothing silently - a line is either delivered, or its absence is visible
-- in the numbers - and that a follower, which stays connected for hours,
-- can neither grow the server nor hold one of its few client slots after
-- it has gone.
---@param T table|{check: fun(string, any, any?): nil}
---@param H table
---@return nil
return function(T, H)
    local check = T.check
    local stream = require("launcher.log_stream")

    -- The count is the title's, kept in a channel; start this file at zero.
    love.thread.getChannel(stream.COUNTER):clear()
    love.thread.getChannel(stream.EPOCH):clear()
    stream.clear()

    check("a state with no reader yet still publishes",
          stream.publish(1.5, "I [APP] one"))
    stream.publish(nil, "I [APP] two")
    local taken = stream.drain()
    check("what was published comes back in order, numbered where it was published",
          #taken == 2 and taken[1].seq == 1 and taken[1].body == "I [APP] one"
          and taken[2].seq == 2 and taken[2].body == "I [APP] two")
    check("with the time it was captured at, when its state had a clock",
          taken[1].at == 1.5 and taken[2].at == nil)
    check("and only once", #stream.drain() == 0)
    stream.publish(2, "I [APP] a\tb\tc")
    check("a body keeps its own tabs",
          stream.drain()[1].body == "I [APP] a\tb\tc")

    for index = 1, 10 do stream.publish(index, "line " .. index) end
    local budgeted = stream.drain(4)
    local remainder = stream.drain()
    check("a reader takes at most its budget, and the rest waits",
          #budgeted == 4 and budgeted[4].body == "line 4"
          and #remainder == 6 and remainder[1].body == "line 5")

    -- The queue is bounded by the publishers, because there may be no
    -- reader at all: a title whose RPC worker never came up must not grow a
    -- log queue for as long as it runs.
    stream.max = 4
    local before = stream.count()
    for index = 1, 10 do stream.publish(index, "burst " .. index) end
    local held = stream.drain()
    check("with nobody reading, only the newest lines are kept",
          #held == 4 and held[1].body == "burst 7" and held[4].body == "burst 10")
    check("and what was dropped shows as numbers nobody was given",
          held[1].seq == before + 7 and stream.count() == before + 10)
    stream.max = 512

    -- Throwing lines away does not hand their numbers out again: a number
    -- names one line for the life of the title, whoever is serving.
    stream.publish(0, "discarded")
    check("clearing drops what is held", stream.clear() == 1 and #stream.drain() == 0)
    stream.publish(0, "kept")
    check("and the numbering goes on from where it was",
          stream.drain()[1].seq == before + 12)

    -- ------------------------------------------------------- the logger
    -- Every state publishes what it logs, itself. The screen's copy of a
    -- worker's line waits for main to draw; this one waits for nobody.
    local log = require("launcher.log")
    H.clock = 50
    log.claim_console()
    H.clock = 51
    log.info("APP", "said once")
    local published = stream.drain()
    check("a logged line is published with its capture time and its body",
          #published == 1 and published[1].at == 1
          and published[1].body == "I [APP] said once")

    local elsewhere = assert(loadfile("src/lua/launcher/log.lua"))()
    elsewhere.adopt_clock(assert(log.zero()), log.epoch())
    H.clock = 52
    elsewhere.warn("RPC", "from a worker")
    local direct = stream.drain()
    check("a line logged in another state is published by that state, at once",
          #direct == 1 and direct[1].seq == published[1].seq + 1
          and direct[1].at == 2 and direct[1].body == "W [RPC] from a worker")
    -- The wedge that matters: main never gets round to draining its sink.
    check("without the main thread having done anything about it",
          #log.lines == 1 and love.thread.getChannel(log.SINK):getCount() == 1)
    log.drain_sink()
    check("and main taking its own copy for the screen publishes nothing twice",
          #log.lines == 2 and #stream.drain() == 0)

    -- What the server serves: the published lines, stamped the way the
    -- console stamps them. Before the wall time is known, that is uptime.
    H.clock = 53
    log.info("APP", "early")
    local early = elsewhere.take_published()
    check("a served line is numbered and stamped, in uptime until the wall time is known",
          #early == 1 and early[1].seq == direct[1].seq + 1
          and early[1].text == "+00:00:03.000  I [APP] early")

    -- The state that keeps the clock says what the wall time is; whoever
    -- serves prints it, though it was never told directly.
    log.set_wall(1797120000 + 3600 + 3)
    check("the wall time the console learned is there for whoever stamps",
          stream.epoch() == 1797120000 + 3600)
    H.clock = 54
    log.info("APP", "dated")
    check("so a line served afterwards carries wall time",
          elsewhere.take_published()[1].text == "01:00:04.000  I [APP] dated")
    check("the same time the console prints for it",
          log.lines[#log.lines] == "01:00:04.000  I [APP] dated")

    -- A suspend the timer did not count: main corrects its clock, and what
    -- followers are served follows, in a state that adopted the old one.
    log.set_wall(1797120000 + 3600 + 4 + 600)
    log.info("APP", "after the suspend")
    check("a corrected wall clock reaches the served lines too",
          elsewhere.take_published()[1].text == "01:10:04.000  I [APP] after the suspend")

    -- A state with no clock captures no time; its line is dated on arrival.
    stream.publish(nil, "I [APP] undated")
    H.clock = 60
    check("a line with no capture time is dated when it is served",
          elsewhere.take_published()[1].text == "01:10:10.000  I [APP] undated")

    -- ------------------------------------------------------- the server
    local rpc = require("launcher.rpc")
    local json = require("launcher.json")
    local OPENER = "JSONRPC/1\n"

    -- A server and a network of scripted connections. `lines` is what the
    -- log has published so far; nil builds a server that was given no log.
    ---@param lines launcher.log_stream.line[]?
    ---@param options table? extra server options
    ---@return table server, table net
    local function serving(lines, options)
        local net = {clock = 100, published = {}, conns = {}, arriving = {}}
        for index, line in ipairs(lines or {}) do net.published[index] = line end

        -- Open a connection; the server accepts it on a later step.
        ---@return table conn
        function net.connect()
            local conn = {fd = 10 + #net.conns, recv = OPENER, sent = "", raw = "",
                          closed = false, stalled = false}
            net.conns[#net.conns + 1] = conn
            net.arriving[#net.arriving + 1] = conn
            return conn
        end

        ---@param fd number
        ---@return table conn
        local function of(fd)
            for _, conn in ipairs(net.conns) do
                if conn.fd == fd then return conn end
            end
            error("no such connection " .. tostring(fd))
        end

        local io = {
            ---@return number?, string
            accept = function()
                local conn = table.remove(net.arriving, 1)
                if not conn then return nil, "would_block" end
                return conn.fd, "10.0.0.2:" .. conn.fd
            end,
            ---@param fd number
            ---@return string?, string?
            recv = function(fd)
                local conn = of(fd)
                -- The peer closed its side: what a read reports once
                -- everything it sent has been taken.
                if #conn.recv == 0 and conn.hung_up then return nil, "eof" end
                if #conn.recv == 0 then return nil, "would_block" end
                local data = conn.recv
                conn.recv = ""
                return data
            end,
            ---@param fd number
            ---@param data string
            ---@return number?, string?
            send = function(fd, data)
                local conn = of(fd)
                -- A peer that stopped reading: its socket takes nothing.
                if conn.stalled then return nil, "would_block" end
                conn.sent = conn.sent .. data
                conn.raw = conn.raw .. data
                return #data
            end,
            ---@param fd number
            ---@return nil
            close = function(fd) of(fd).closed = true end,
        }
        local server_options = {
            ---@return number
            clock = function() return net.clock end,
            log_backlog = 5,
            log_keepalive = 25,
            idle_timeout = 20,
            ---@param budget integer?
            ---@return launcher.log_stream.line[]
            log_source = lines and function(budget)
                local batch = {}
                for _ = 1, (budget or 64) do
                    local item = table.remove(net.published, 1)
                    if item == nil then break end
                    batch[#batch + 1] = item
                end
                return batch
            end or nil}
        for key, value in pairs(options or {}) do server_options[key] = value end
        return rpc.new(io, 1, server_options), net
    end

    ---@param conn table
    ---@param request table
    ---@return nil
    local function ask(conn, request)
        local text = assert(json.encode(request))
        local n = #text
        conn.recv = conn.recv .. string.char(n % 256, math.floor(n / 256) % 256,
            math.floor(n / 65536) % 256, math.floor(n / 16777216) % 256) .. text
    end

    -- Read every frame the server has written to a connection, replies and
    -- notifications alike: a follower's connection carries both.
    ---@param conn table
    ---@return table[] frames
    local function frames(conn)
        local out, rest = {}, conn.sent
        conn.sent = ""
        while #rest >= 4 do
            local a, b, c, d = rest:byte(1, 4)
            local n = a + b * 256 + c * 65536 + d * 16777216
            if #rest < 4 + n then break end
            out[#out + 1] = assert(json.decode(rest:sub(5, 4 + n)))
            rest = rest:sub(5 + n)
        end
        return out
    end

    ---@param server table
    ---@param times integer?
    ---@return nil
    local function pump(server, times)
        for _ = 1, (times or 6) do server:step() end
    end

    -- A heartbeat: a length with nothing after it.
    ---@param conn table
    ---@return nil
    local function heartbeat(conn)
        conn.recv = conn.recv .. "\0\0\0\0"
    end

    -- Connect and subscribe; returns the connection with the reply read.
    ---@param server table
    ---@param net table
    ---@param params table? what to subscribe with
    ---@return table conn, table reply
    local function follower(server, net, params)
        local conn = net.connect()
        ask(conn, {jsonrpc = "2.0", id = 1, method = "log.subscribe", params = params})
        pump(server)
        return conn, frames(conn)[1]
    end

    -- A follower is sent what just happened, then everything after it,
    -- without ever asking again.
    local server, net = serving({{seq = 1, text = "boot one"},
                                 {seq = 2, text = "boot two"}})
    local conn, opening = follower(server, net)
    check("subscribing answers with the lines the server holds",
          opening.id == 1 and #opening.result.lines == 2
          and opening.result.first == 1 and opening.result.last == 2
          and opening.result.lines[1] == "boot one")

    net.published[1] = {seq = 3, text = "later"}
    pump(server)
    local pushed = frames(conn)
    check("a line published afterwards is written without being asked for",
          #pushed == 1 and pushed[1].method == "log" and pushed[1].id == nil
          and pushed[1].params.lines[1] == "later"
          and pushed[1].params.first == 3 and pushed[1].params.last == 3)
    check("a notification is a frame with a method and no id, as the spec has it",
          pushed[1].jsonrpc == "2.0")

    pump(server)
    check("and nothing is written while the log is quiet", #frames(conn) == 0)

    -- Silence is not proof that the peer is still there, so the server
    -- writes anyway, eventually.
    conn.raw = ""
    net.clock = net.clock + 26
    pump(server)
    local beat = frames(conn)
    check("a quiet follower is sent an empty log frame as a keepalive",
          #beat == 1 and beat[1].method == "log" and #beat[1].params.lines == 0
          and beat[1].params.last == 3 and beat[1].params.first == 4)
    -- Both clients read `lines` as a list. An empty Lua table has no shape
    -- of its own, so what goes on the wire is pinned here in bytes.
    check("whose empty list of lines is a JSON array, not an object",
          conn.raw:find('"lines":[]', 1, true) ~= nil)

    -- A follower that falls out of the server's hold learns it from the
    -- numbers.
    for index = 4, 12 do
        net.published[#net.published + 1] = {seq = index, text = "burst " .. index}
    end
    pump(server, 1)
    local burst = frames(conn)
    check("a follower is told which lines it is getting, so a gap shows",
          #burst == 1 and burst[1].params.lines[1] == "burst 8"
          and burst[1].params.first == 8 and burst[1].params.last == 12)
    check("the server keeps only its backlog of lines", burst[1].params.held == 5)

    -- What was written is not kept. A follower stays for hours; a server
    -- that kept every byte it ever sent one would grow for as long.
    pump(server)
    check("bytes that were written are dropped from the connection",
          server.clients[1].outbox == "" and server.clients[1].sent == 0)

    -- A heartbeat is below the protocol: received, and that is all.
    local requests = server.journal_seq
    heartbeat(conn)
    heartbeat(conn)
    pump(server)
    check("a heartbeat is not a request: nothing is journalled and nothing answered",
          server.journal_seq == requests and #frames(conn) == 0 and not conn.closed)

    -- A quiet follower is not an idle client: it outlives the idle timeout
    -- for as long as it answers what it is sent.
    local kept = 0
    for _ = 1, 20 do
        net.clock = net.clock + 15
        pump(server, 2)
        local sent = #frames(conn)
        kept = kept + sent
        if sent > 0 then heartbeat(conn) end
    end
    check("a follower that answers is never closed for being quiet",
          not conn.closed and kept >= 10)

    -- Unsubscribing stops it, and the connection stays usable.
    ask(conn, {jsonrpc = "2.0", id = 2, method = "log.unsubscribe"})
    pump(server)
    local off = frames(conn)
    check("unsubscribing is answered and says what it was",
          #off == 1 and off[1].result.following == false
          and off[1].result.was_following == true)
    net.published[1] = {seq = 13, text = "after unsubscribe"}
    pump(server)
    check("and no more lines are written", #frames(conn) == 0)
    ask(conn, {jsonrpc = "2.0", id = 3, method = "ping"})
    pump(server)
    check("the connection still answers ordinary calls", #frames(conn) == 1)
    net.clock = net.clock + 21
    pump(server)
    check("and is an ordinary client again, closed when it goes idle", conn.closed)

    -- Reading without following, for one look at the log.
    local once, once_net = serving({{seq = 1, text = "a"}, {seq = 2, text = "b"}})
    local looker = once_net.connect()
    ask(looker, {jsonrpc = "2.0", id = 1, method = "log.tail", params = {from = 1}})
    pump(once)
    local tail = frames(looker)
    check("log.tail gives the lines after a position and subscribes to nothing",
          #tail == 1 and #tail[1].result.lines == 1
          and tail[1].result.lines[1] == "b")
    once_net.published[1] = {seq = 3, text = "c"}
    pump(once)
    check("so nothing is pushed to it", #frames(looker) == 0)
    -- Line numbers start again with every title session. A reader that
    -- comes back with a position from the last one must not be made to wait
    -- until this session has logged as many lines.
    ask(looker, {jsonrpc = "2.0", id = 2, method = "log.tail", params = {from = 5000}})
    pump(once)
    local stale = frames(looker)
    check("a position from an earlier session is answered with everything held",
          #stale == 1 and #stale[1].result.lines == 3 and stale[1].result.first == 1)

    -- A server that was given no log does not have the methods: it must not
    -- answer with an empty log, which reads as "nothing was logged".
    local bare, bare_net = serving(nil)
    local asker = bare_net.connect()
    ask(asker, {jsonrpc = "2.0", id = 1, method = "log.tail"})
    ask(asker, {jsonrpc = "2.0", id = 2, method = "log.subscribe"})
    pump(bare)
    local refused = frames(asker)
    check("a server without a log answers both methods as not found",
          #refused == 2 and refused[1].error.code == -32601
          and refused[2].error.code == -32601)
    bare_net.clock = bare_net.clock + 26
    pump(bare)
    check("and a refused subscription follows nothing",
          #frames(asker) == 0 and asker.closed)

    -- A follower whose socket stopped taking bytes: it must not grow the
    -- server while it lasts, and it must not last.
    local slow, slow_net = serving({{seq = 1, text = "first"}})
    local stuck = follower(slow, slow_net)
    stuck.stalled = true
    for index = 2, 400 do
        slow_net.published[#slow_net.published + 1] =
            {seq = index, text = ("line %d %s"):format(index, ("x"):rep(40))}
        slow:step()
    end
    local session = slow.clients[1]
    local waiting = session and (#session.outbox - session.sent) or -1
    check("one frame at most waits for a follower that is not reading",
          waiting > 0 and waiting < 5 * 80 + 200,
          "bytes waiting: " .. tostring(waiting))
    slow_net.clock = slow_net.clock + 19
    slow:step()
    check("it is given the idle timeout to take what it was sent",
          not stuck.closed)
    slow_net.clock = slow_net.clock + 2
    slow:step()
    check("and is closed when it does not, like any client that stalled",
          stuck.closed and #slow.clients == 0)

    -- A follower that closes its connection is gone at once: the read that
    -- finds the end of its stream is all the detection that takes.
    local leaving, leaving_net = serving({{seq = 1, text = "x"}})
    local left = follower(leaving, leaving_net)
    left.hung_up = true
    pump(leaving, 2)
    check("a follower that closed its connection is dropped on the next pass",
          left.closed and #leaving.clients == 0)

    -- One that VANISHED closes nothing, and its socket goes on taking what
    -- is written to it. It is found by what it no longer sends.
    local ghost_server, ghost_net = serving({{seq = 1, text = "x"}})
    local ghost, ghost_reply = follower(ghost_server, ghost_net)
    check("a follower is told how long it may be left in silence",
          ghost_reply.result.keepalive == 25)
    for _ = 1, 11 do
        ghost_net.clock = ghost_net.clock + 5
        pump(ghost_server, 2)
    end
    check("two keepalives it did not answer are not yet enough",
          not ghost.closed and #frames(ghost) == 2)
    ghost_net.clock = ghost_net.clock + 1
    pump(ghost_server, 3)
    local unanswered = frames(ghost)
    check("then it is told that nothing was heard from it, and closed",
          ghost.closed and #ghost_server.clients == 0 and #unanswered == 1
          and unanswered[1].params["end"] == "nothing heard from this follower for 56 s")

    -- A follower may ask to be checked on more often: it learns sooner
    -- that the console is gone, and is found sooner when it is.
    local quick_server, quick_net = serving({{seq = 1, text = "x"}})
    local quick, quick_reply = follower(quick_server, quick_net, {keepalive = 2})
    check("the keepalive it asked for is the one it is told", quick_reply.result.keepalive == 2)
    quick_net.clock = quick_net.clock + 2.5
    pump(quick_server, 2)
    check("and the one it gets", #frames(quick) == 1)
    quick_net.clock = quick_net.clock + 7
    pump(quick_server, 3)
    check("so an unanswered one is noticed within seconds", quick.closed)
    local _, tiny = follower(quick_server, quick_net, {keepalive = 0.001})
    local _, huge = follower(quick_server, quick_net, {keepalive = 86400})
    check("within bounds: a follower can neither be hammered nor left for hours",
          tiny.result.keepalive == 1 and huge.result.keepalive == 60)

    -- Followers are bounded and the newest wins: the slots a follower may
    -- hold never include the ones ordinary calls need.
    local busy, busy_net = serving({{seq = 1, text = "x"}}, {max_clients = 4})
    local first = follower(busy, busy_net)
    local second = follower(busy, busy_net)
    check("two connections may follow at once",
          busy.clients[1].follows and busy.clients[2].follows)
    local third, third_reply = follower(busy, busy_net)
    pump(busy)
    local farewell = frames(first)
    check("a third follower is accepted", third_reply.result ~= nil and not third.closed)
    check("and the oldest is told why it is being closed, then closed",
          #farewell == 1 and farewell[1].method == "log"
          and farewell[1].params["end"] == "displaced by a newer follower"
          and #farewell[1].params.lines == 0 and first.closed)
    check("the one in between keeps following", not second.closed)
    busy_net.published[1] = {seq = 2, text = "to the two that remain"}
    pump(busy)
    check("and both remaining followers get the next line",
          #frames(second) == 1 and #frames(third) == 1 and #frames(first) == 0)
    -- Two followers out of four slots: the other two are for calls, always.
    local caller, other = busy_net.connect(), busy_net.connect()
    ask(caller, {jsonrpc = "2.0", id = 1, method = "ping"})
    ask(other, {jsonrpc = "2.0", id = 1, method = "ping"})
    pump(busy)
    check("followers leave room for ordinary clients",
          #frames(caller) == 1 and #frames(other) == 1)
end
