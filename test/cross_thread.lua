-- launcher.shared_memory + launcher.cross_thread: the shared-memory transport that replaces channel
-- round trips between threads.
--
-- These run against real ffi memory, so the ring arithmetic - wrap,
-- fullness, index rollover, framing - is genuinely exercised rather than
-- simulated. What cannot be exercised offline is concurrency itself: the
-- barrier and the kernel wait are injected, and the checks below pin down
-- WHERE they must be called, since getting that ordering wrong produces a
-- lost wakeup or a torn read that only ever shows up on hardware.
---@param T table
---@param H table
---@return nil
return function(T, H)
    local ffi = require("ffi")
    local shared_memory = require("launcher.shared_memory")
    local xt = require("launcher.cross_thread")

    -- ------------------------------------------------------------- shared_memory
    do
        local before = shared_memory.owned()
        local r = shared_memory.create(ffi, 4096, "test")
        T.check("a region reports its size", r.size == 4096)
        T.check("a region is cache-line aligned", r.address % shared_memory.ALIGN == 0)
        T.check("a region is anchored against collection",
                shared_memory.owned() == before + 1)
        collectgarbage("collect") collectgarbage("collect")
        -- Writing after a forced collection: an unanchored buffer would be
        -- freed here and this would corrupt the heap rather than fail
        -- cleanly, so the check is that it still behaves.
        r.ptr[0], r.ptr[4095] = 0xAB, 0xCD
        T.check("anchored memory survives a collection",
                r.ptr[0] == 0xAB and r.ptr[4095] == 0xCD)

        local att = shared_memory.attach(ffi, r.address, r.size)
        T.check("attaching reaches the same bytes", att.ptr[0] == 0xAB)
        att.ptr[1] = 0x42
        T.check("writes through an attachment are visible to the owner",
                r.ptr[1] == 0x42)
        T.check("an attachment knows it does not own the memory",
                att.attached == true and r.attached == nil)
        T.check("an unaligned address is refused",
                not pcall(shared_memory.attach, ffi, r.address + 1, r.size))
        T.check("a zero size is refused", not pcall(shared_memory.create, ffi, 0))
    end

    -- ------------------------------------------------------- ring basics
    ---@param capacity integer
    ---@param deps table?
    ---@return table producer
    ---@return table consumer
    ---@return table region
    local function ring(capacity, deps)
        local region = shared_memory.create(ffi, xt.OVERHEAD + capacity, "ring")
        xt.format(ffi, region, capacity)
        local tx = assert(xt.producer(ffi, region, deps))
        local rx = assert(xt.consumer(ffi, region, deps))
        return tx, rx, region
    end

    do
        local tx, rx = ring(xt.MIN_CAPACITY)
        T.check("an empty ring polls nothing", rx:poll() == nil)
        T.check("a message is accepted", tx:send("hello") == true)
        T.check("the message comes back whole", rx:poll() == "hello")
        T.check("the ring is empty again", rx:poll() == nil and rx:pending() == 0)

        tx:send("one") tx:send("two") tx:send("three")
        T.check("messages keep their order",
                rx:poll() == "one" and rx:poll() == "two" and rx:poll() == "three")

        T.check("an empty message round-trips", tx:send("") and rx:poll() == "")
        local binary = string.char(0, 1, 255, 0, 10, 13)
        T.check("NUL and newline bytes survive",
                tx:send(binary) and rx:poll() == binary)
    end

    -- A ring that is not formatted is not a ring: a consumer attaching to
    -- stale memory must refuse rather than interpret whatever is there.
    do
        local region = shared_memory.create(ffi, xt.OVERHEAD + 2048, "raw")
        local tx, why = xt.producer(ffi, region)
        T.check("an unformatted region is refused",
                tx == nil and tostring(why):find("not a ring", 1, true) ~= nil)
    end

    -- ------------------------------------------------ capacity and wrap
    do
        local cap = xt.MIN_CAPACITY
        local tx, rx = ring(cap)
        T.check("a message larger than the ring is rejected, not truncated",
                (select(2, tx:send(string.rep("x", cap)))) == "message larger than the ring")

        -- Fill, then confirm the next send reports full instead of
        -- overwriting unread bytes.
        local body = string.rep("a", 100)
        local accepted = 0
        while tx:send(body) do accepted = accepted + 1 end
        T.check("a full ring reports full", select(2, tx:send(body)) == "full")
        T.check("fullness accounts for framing overhead",
                accepted == math.floor(cap / (100 + 4)))
        local drained = 0
        while rx:poll() do drained = drained + 1 end
        T.check("everything written is readable", drained == accepted)
        T.check("the ring accepts again after draining", tx:send(body) == true)
    end

    -- The payload wraps the end of the buffer: this is where a naive
    -- single memcpy silently corrupts a message.
    do
        local cap = xt.MIN_CAPACITY
        local tx, rx = ring(cap)
        local filler = string.rep("f", 200)
        for _ = 1, 4 do tx:send(filler) rx:poll() end -- advance near the end
        local payload = ""
        for i = 1, 300 do payload = payload .. string.char(i % 256) end
        T.check("a wrapping payload is accepted", tx:send(payload) == true)
        T.check("a wrapping payload comes back byte-identical",
                rx:poll() == payload)
        -- And a header that straddles the wrap point.
        for _ = 1, 3 do tx:send(filler) rx:poll() end
        local p2 = string.rep("z", 150)
        T.check("a message after many wraps still round-trips",
                tx:send(p2) and rx:poll() == p2)
    end

    -- Sustained traffic: indices must stay consistent over many wraps.
    do
        local tx, rx = ring(2048)
        local ok = true
        for i = 1, 500 do
            local m = string.rep(string.char(65 + i % 26), (i * 7) % 300 + 1)
            if not tx:send(m) then ok = false break end
            if rx:poll() ~= m then ok = false break end
        end
        T.check("500 messages survive repeated wrapping", ok)
        T.check("counters agree", tx.sent == 500 and rx.received == 500)
    end

    -- --------------------------------------------- ordering requirements
    -- The barrier and the wake are native calls, which cost about 43 us
    -- each on this VM. Where they are taken is therefore both a
    -- correctness property and the whole performance story, so both are
    -- pinned here rather than left to inspection.
    do
        local events = {}
        local deps = {
            ---@return nil
            barrier = function() events[#events+1] = "barrier" end,
            ---@return nil
            wake = function() events[#events+1] = "wake" end}
        local region = shared_memory.create(ffi, xt.OVERHEAD + 2048, "ordered")
        xt.format(ffi, region, 2048)
        local tx = xt.producer(ffi, region, deps)
        local rx = xt.consumer(ffi, region, deps)

        -- Staging is pure memory: nothing is published, so nothing needs
        -- ordering and nothing may be woken.
        tx:stage("a") tx:stage("b") tx:stage("c")
        T.check("staging costs no native calls", #events == 0)
        T.check("staged messages are invisible to the consumer",
                rx:poll() == nil)

        -- One barrier for the whole batch, and no wake because nobody has
        -- announced that they are asleep.
        T.check("commit publishes every staged message", tx:commit() == 3)
        T.check("a batch of any size costs one barrier",
                #events == 1 and events[1] == "barrier")
        T.check("a polling consumer is never woken", events[2] == nil)
        T.check("all three arrive in order",
                rx:poll() == "a" and rx:poll() == "b" and rx:poll() == "c")

        -- The read side takes a barrier only when it actually consumes,
        -- and only to release the space it has finished reading.
        events = {}
        T.check("an empty poll makes no native call",
                rx:poll() == nil and #events == 0)
        tx:send("d")
        events = {}
        rx:poll()
        T.check("receiving a message costs no native call", #events == 0)
        T.check("space is held back until released", rx.unreleased > 0)
        T.check("releasing hands space back behind one barrier",
                rx:release() > 0 and #events == 1 and events[1] == "barrier")
        events = {}
        T.check("releasing nothing is free",
                rx:release() == 0 and #events == 0)

        -- A consumer that never releases would stall the producer, so a
        -- steady stream releases on its own.
        events = {}
        local small = string.rep("s", 64)
        for _ = 1, 40 do tx:send(small) rx:poll() end
        local barriers = 0
        for _, e in ipairs(events) do if e == "barrier" then barriers = barriers + 1 end end
        T.check("a steady stream releases without being asked",
                rx.unreleased < 2048)
        -- Both ends share one event log here, so 40 round trips cost 40
        -- producer barriers plus whatever the reader needed: the check is
        -- that the reader added only a handful, not one per message.
        T.check("the read side adds only a few barriers per 40 messages",
                barriers >= 40 and barriers <= 45)

        -- A sleeping consumer must be woken, and says so in shared memory.
        events = {}
        local waiters = ffi.cast("uint32_t *",
            ffi.cast("uintptr_t", region.address + 196))
        waiters[0] = 1
        tx:send("e")
        T.check("a waiting consumer is woken",
                events[1] == "barrier" and events[2] == "wake" and #events == 2)
        waiters[0] = 0
        events = {}
        tx:send("f")
        T.check("no wake once the consumer stops waiting", #events == 1)

        -- An empty commit must not pay for ordering it does not need.
        events = {}
        T.check("committing nothing is free",
                tx:commit() == 0 and #events == 0)
    end

    -- A blocking wait must sample the sequence word BEFORE its last poll.
    -- The other order loses a wakeup that lands in between and hangs.
    do
        local region = shared_memory.create(ffi, xt.OVERHEAD + 2048, "waiter")
        xt.format(ffi, region, 2048)
        local waited = {}
        local tx = xt.producer(ffi, region)
        local rx = xt.consumer(ffi, region, {
            ---@param addr integer
            ---@param expected integer
            ---@param ns integer
            ---@return nil
            wait = function(addr, expected, ns)
            waited[#waited+1] = {addr = addr, expected = expected, ns = ns}
        end})
        T.check("a wait on an empty ring reaches the kernel",
                rx:wait(1000) == nil and #waited == 1)
        T.check("the wait is on the sequence word, not the data",
                waited[1].addr == region.address + 192 and waited[1].ns == 1000)
        local seq_before = waited[1].expected

        tx:send("ready")
        waited = {}
        T.check("a wait with a message pending returns it without sleeping",
                rx:wait(1000) == "ready" and #waited == 0)

        tx:send("again")
        rx:poll()
        waited = {}
        rx:wait(5)
        T.check("the expected sequence tracks the producer's publishes",
                waited[1].expected == seq_before + 2)

        local nowait = xt.consumer(ffi, region)
        T.check("waiting without a blocking primitive says so, not hangs",
                select(2, nowait:wait(10)) == "no blocking primitive available")
    end

    -- Two rings are how a pair of threads talk both ways: one producer and
    -- one consumer each, never a shared ring.
    do
        local up_tx, up_rx = ring(2048)
        local dn_tx, dn_rx = ring(2048)
        up_tx:send("request")
        T.check("the request ring carries one way", up_rx:poll() == "request")
        dn_tx:send("reply")
        T.check("the reply ring carries the other way", dn_rx:poll() == "reply")
        T.check("the rings are independent",
                up_rx:poll() == nil and dn_rx:poll() == nil)
    end

    -- A big message is the whole point of this over a channel.
    do
        local tx, rx = ring(xt.DEFAULT_CAPACITY)
        local big = string.rep("0123456789", 12000) -- 120 KB
        T.check("a 120 KB message is accepted", tx:send(big) == true)
        local got = rx:poll()
        T.check("a 120 KB message comes back intact",
                got == big and #got == #big)
    end
end
