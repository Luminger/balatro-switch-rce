-- Cross-thread message transport: a single-producer/single-consumer ring
-- in shared process memory, signalled through the address arbiter.
--
-- This replaces a love.thread channel round trip for anything that cares
-- about latency or size. A channel copies the payload, takes a lock and
-- hands the wakeup to the scheduler; worse, routing a request through the
-- main thread means waiting on a loop that pumps events, may paint a whole
-- console frame, and blocks outright for the duration of any native call
-- it makes.
--
-- Here the bytes never move between threads at all - both sides address
-- the same memory - and the consumer chooses how it waits:
--
--   poll()  pure loads, no syscall. The low-latency path.
--   wait()  blocks in the kernel on the sequence word until the producer
--           wakes it or the timeout expires. The idle path, so a serving
--           thread costs nothing while there is no work.
--
-- COST MODEL. A native call on this VM costs around 43 us: the DynASM FFI
-- blocks are missing from the interpreter, so there is no direct call path
-- and everything goes through the fiber/launder bridge. That number, not
-- the instruction it ends up executing, is what the design has to minimise.
-- A barrier instruction is nanoseconds; reaching it is not.
--
-- So the steady state costs NO native calls at all:
--
--   consuming    zero. See the ordering note below - the read side needs
--                no barrier, and a poll that finds nothing touches only
--                two words of memory.
--   producing    one barrier per COMMIT, not per message. Messages are
--                staged and published together, so a batch of any size
--                costs the same single ordering operation.
--   waking       only when a consumer is actually asleep, which it
--                announces in shared memory. A polling consumer is never
--                woken, so the producer makes no syscall at all.
--
-- MEMORY ORDERING. ARM is weakly ordered and LuaJIT emits no barriers.
--
-- The PRODUCER needs store-store ordering: the payload must be visible
-- before the index that publishes it, and there is no dependency between
-- those stores to enforce it. That is the one barrier, taken at commit.
--
-- The CONSUMER needs none. It loads the index and then loads payload bytes
-- at an address DERIVED from that index, and ARM guarantees address
-- dependency ordering: a load cannot observe data older than the load that
-- produced its own address. This is the standard dependency-ordered
-- consume, and it is why polling is free here.
--
-- The barrier is injected rather than assumed: offline it is a no-op (one
-- thread, no reordering to observe), on hardware it is launcher.sync's gadget.
-- SPSC ONLY. One producer, one consumer per ring. Two threads talking both
-- ways use two rings. This is deliberate: a multi-producer ring needs
-- atomic compare-and-swap, which this Lua has no access to, and faking it
-- with a lock would reintroduce exactly the cost this exists to avoid.
local M = {}

-- "LXTR". Written and checked by the two ends of one ring, both of which
-- come from the same build, and never persisted - so this names the
-- transport rather than carrying any compatibility promise.
M.MAGIC = 0x4c585452
M.VERSION = 1

-- Header words live on separate 64-byte lines: the producer writes head
-- constantly and the consumer writes tail constantly, and sharing a cache
-- line between them would make every message an inter-core transfer.
local OFF_MAGIC, OFF_VERSION, OFF_CAPACITY = 0, 4, 8
local OFF_HEAD, OFF_TAIL, OFF_SEQ = 64, 128, 192
-- How many consumers are blocked in the kernel. The producer reads this to
-- decide whether a wake syscall is needed at all; while the consumer polls
-- it stays zero and the producer never enters the kernel.
local OFF_WAITERS = 196
local OFF_DATA = 256
M.OVERHEAD = OFF_DATA

local U32 = 4294967296

-- A ring must be able to hold at least one useful message plus its header.
M.MIN_CAPACITY = 1024
M.DEFAULT_CAPACITY = 256 * 1024

-- A uint32 view of the header word at `offset` within the region.
---@param ffi table
---@param region table shared-memory region, with address and size
---@param offset integer byte offset from the region base
---@return any pointer uint32_t* at region.address + offset
local function u32ptr(ffi, region, offset)
    return ffi.cast("uint32_t *", ffi.cast("uintptr_t", region.address + offset))
end

-- Lay out a ring in a region. Called once by the owner BEFORE the address
-- is published; a consumer that attaches to an unformatted region would
-- read whatever the allocator left behind, so attach() verifies the magic.
---@param ffi table
---@param region table shared-memory region to lay the ring out in
---@param capacity integer? ring bytes; the rest of the region by default
---@return integer capacity
function M.format(ffi, region, capacity)
    capacity = capacity or (region.size - OFF_DATA)
    assert(capacity >= M.MIN_CAPACITY, "ring capacity is too small")
    assert(region.size >= OFF_DATA + capacity, "region is too small for the ring")
    local h = u32ptr(ffi, region, 0)
    for i = 0, (OFF_DATA / 4) - 1 do h[i] = 0 end
    u32ptr(ffi, region, OFF_CAPACITY)[0] = capacity
    u32ptr(ffi, region, OFF_VERSION)[0] = M.VERSION
    -- Magic last: it is the publish of the layout itself.
    u32ptr(ffi, region, OFF_MAGIC)[0] = M.MAGIC
    return capacity
end

-- The header view that a producer or consumer addresses the ring through.
-- Every index is a uint32 word in shared memory, so each pointer field is a
-- live view of what the other side last published rather than a copy.
---@class launcher.cross_thread.ring
---@field capacity integer ring bytes, header excluded
---@field head any uint32_t* index the producer publishes
---@field tail any uint32_t* index the consumer publishes
---@field seq any uint32_t* sequence word a blocked consumer sleeps on
---@field waiters any uint32_t* consumers currently blocked in the kernel
---@field data any uint8_t* first byte of the ring itself
---@field seq_address integer address of the sequence word, for wait/wake

-- Attach to a formatted region, refusing one that is not a ring.
---@param ffi table
---@param region table shared-memory region formatted by M.format
---@return launcher.cross_thread.ring? ring
---@return string? reason
local function open(ffi, region)
    local magic = u32ptr(ffi, region, OFF_MAGIC)[0]
    if magic ~= M.MAGIC then
        return nil, ("not a ring: magic 0x%08x"):format(tonumber(magic))
    end
    -- These words come from memory another thread owns, so a read that
    -- will not convert is treated as a header that does not describe a
    -- ring. Without that, the capacity check below compares nil and
    -- raises, turning a rejection into an error inside the transport.
    local version = tonumber(u32ptr(ffi, region, OFF_VERSION)[0])
    if version ~= M.VERSION then
        return nil, ("ring version %s, expected %d")
            :format(tostring(version), M.VERSION)
    end
    local capacity = tonumber(u32ptr(ffi, region, OFF_CAPACITY)[0])
    if capacity == nil then return nil, "ring capacity is unreadable" end
    if capacity < M.MIN_CAPACITY or OFF_DATA + capacity > region.size then
        return nil, "ring capacity does not fit the region"
    end
    return {capacity = capacity,
            head = u32ptr(ffi, region, OFF_HEAD),
            tail = u32ptr(ffi, region, OFF_TAIL),
            seq = u32ptr(ffi, region, OFF_SEQ),
            waiters = u32ptr(ffi, region, OFF_WAITERS),
            data = ffi.cast("uint8_t *",
                            ffi.cast("uintptr_t", region.address + OFF_DATA)),
            seq_address = region.address + OFF_SEQ}
end

-- Indices are monotonic counters taken modulo 2^32, so the difference is
-- the used byte count without needing a spare slot or a wrap flag.
---@param ring launcher.cross_thread.ring
---@return integer bytes published and not yet released
local function used(ring)
    return (tonumber(ring.head[0]) - tonumber(ring.tail[0])) % U32
end

---@return nil
-- The stand-in for a primitive this build does not have.
--
-- It takes whatever its real counterparts take, because it is called in
-- their place: a barrier takes nothing, a wake takes an address and a count.
-- Declared as taking nothing, it reported every one of those call sites as
-- passing too many arguments, and the honest reading of that report is that
-- the stand-in's signature was wrong, not the calls.
---@param ... any whatever the primitive being stood in for accepts
---@return nil
local function nop(...) end

-- --------------------------------------------------------------- producer

-- The sending end of a ring. `deps.barrier()` orders the staged payload
-- before the index that publishes it, and `deps.wake(address, count)` wakes a
-- consumer that is blocked; both default to no-ops, which is what offline
-- wants, where there is one thread and nothing to wake.
---@param ffi table
---@param region table shared-memory region formatted by M.format
---@param deps table? barrier and wake, as launcher.sync binds them
---@return table? producer
---@return string? reason
function M.producer(ffi, region, deps)
    deps = deps or {}
    local ring, why = open(ffi, region)
    if not ring then return nil, why end
    local barrier = deps.barrier or nop
    local wake = deps.wake or nop
    local self = {capacity = ring.capacity, region = region, sent = 0,
                  rejected = 0, staged = 0,
                  -- The producer's private head: advanced by stage(),
                  -- published by commit().
                  head = tonumber(u32ptr(ffi, region, OFF_HEAD)[0])}

    -- Copy a string in at `pos`, splitting it around the end of the ring.
    ---@param pos integer offset into the ring, already reduced modulo capacity
    ---@param str string
    ---@return nil
    local function put(pos, str)
        local n = #str
        local first = math.min(n, ring.capacity - pos)
        ffi.copy(ring.data + pos, str, first)
        if first < n then
            ffi.copy(ring.data, str:sub(first + 1), n - first)
        end
    end

    -- Stage a message. Returns true, or nil plus a reason.
    --
    -- A full ring is a normal outcome the caller retries; it is never
    -- silently dropped, because a dropped request surfaces later as an
    -- unexplained timeout.
    --
    -- The bytes land in the ring immediately but the index is NOT advanced
    -- until commit(), so nothing is visible to the consumer yet. That is
    -- what lets a batch of any size share one ordering operation.
    ---@param str string
    ---@return boolean? ok
    ---@return string? reason "full" or "message larger than the ring"
    function self:stage(str)
        assert(type(str) == "string", "cross_thread message must be a string")
        local n = #str
        -- Staged-but-uncommitted bytes count as used: the consumer has not
        -- seen them, but they must not be overwritten either.
        local free = ring.capacity - ((self.head - tonumber(ring.tail[0])) % U32)
        if n + 4 > ring.capacity then
            self.rejected = self.rejected + 1
            return nil, "message larger than the ring"
        end
        if n + 4 > free then
            self.rejected = self.rejected + 1
            return nil, "full"
        end
        local pos = self.head % ring.capacity
        put(pos, string.char(n % 256, math.floor(n / 256) % 256,
                             math.floor(n / 65536) % 256,
                             math.floor(n / 16777216) % 256))
        put((pos + 4) % ring.capacity, str)
        self.head = (self.head + 4 + n) % U32
        self.staged = self.staged + 1
        return true
    end

    -- Publish everything staged. One barrier, one conditional wake,
    -- regardless of how many messages are being published.
    ---@return integer published messages made visible by this commit
    function self:commit()
        if self.staged == 0 then return 0 end
        local n = self.staged
        -- The payload must be visible before the index that publishes it.
        barrier()
        ring.head[0] = self.head
        ring.seq[0] = (tonumber(ring.seq[0]) + 1) % U32
        self.sent = self.sent + n
        self.staged = 0
        -- Only pay for a syscall when somebody is actually blocked. The
        -- seq bump above is published by the same barrier, so a consumer
        -- about to sleep will see it and not sleep at all.
        if tonumber(ring.waiters[0]) > 0 then wake(ring.seq_address, -1) end
        return n
    end

    -- Stage and publish one message. The convenient spelling; prefer
    -- stage() + commit() when sending several at once, which costs the
    -- same single barrier for the whole batch.
    ---@param str string
    ---@return boolean? ok
    ---@return string? reason
    function self:send(str)
        local ok, why = self:stage(str)
        if not ok then return nil, why end
        self:commit()
        return true
    end

    ---@return integer
    function self:used() return used(ring) end

    ---@return integer
    function self:free() return ring.capacity - used(ring) end
    return self
end

-- --------------------------------------------------------------- consumer

-- The receiving end of a ring. `deps.barrier()` orders the payload read
-- before the release that hands its bytes back, and `deps.wait(address,
-- expected, timeout_ns)` blocks on the sequence word; without a wait, this
-- consumer can only poll.
---@param ffi table
---@param region table shared-memory region formatted by M.format
---@param deps table? barrier and wait, as launcher.sync binds them
---@return table? consumer
---@return string? reason
function M.consumer(ffi, region, deps)
    deps = deps or {}
    local ring, why = open(ffi, region)
    if not ring then return nil, why end
    local barrier = deps.barrier or nop
    local wait = deps.wait
    local self = {capacity = ring.capacity, region = region, received = 0,
                  -- The consumer's private tail: advanced by poll(),
                  -- published by release(). Space is handed back in
                  -- batches for the same reason messages are published in
                  -- batches - the ordering operation is a native call.
                  tail = tonumber(u32ptr(ffi, region, OFF_TAIL)[0]),
                  unreleased = 0}
    -- Hand space back once a quarter of the ring is consumed but
    -- unreleased, so a steady stream never stalls the producer while still
    -- amortising the barrier over many messages.
    local release_threshold = math.floor(ring.capacity / 4)

    -- Read `n` bytes out at `pos`, splitting around the end of the ring.
    ---@param pos integer offset into the ring, already reduced modulo capacity
    ---@param n integer
    ---@return string
    local function take(pos, n)
        local first = math.min(n, ring.capacity - pos)
        local out = ffi.string(ring.data + pos, first)
        if first < n then
            out = out .. ffi.string(ring.data, n - first)
        end
        return out
    end

    -- Non-blocking. Returns a message, or nil when the ring is empty.
    --
    -- No barrier: the payload address is DERIVED from the index that was
    -- just loaded, and ARM orders a load against the load that produced its
    -- address. An empty poll touches two words and makes no native call, so
    -- spinning here is as cheap as the hardware allows.
    ---@return string? message nil when the ring is empty
    ---@return string? reason set only when the ring is malformed
    function self:poll()
        local available = (tonumber(ring.head[0]) - self.tail) % U32
        if available == 0 then return nil end
        if available < 4 then return nil, "truncated header" end
        local pos = self.tail % ring.capacity
        local h = take(pos, 4)
        local a, b, c, d = h:byte(1, 4)
        local n = a + b * 256 + c * 65536 + d * 16777216
        if n + 4 > available then return nil, "truncated message" end
        local message = take((pos + 4) % ring.capacity, n)
        self.tail = (self.tail + 4 + n) % U32
        self.unreleased = self.unreleased + 4 + n
        self.received = self.received + 1
        if self.unreleased >= release_threshold then self:release() end
        return message
    end

    -- Publish how far reading has got, handing that space back to the
    -- producer.
    --
    -- The barrier is what stops the release becoming visible before the
    -- payload has actually been read out: without it the producer could
    -- overwrite bytes still being copied. One barrier covers the whole
    -- batch, whatever its size.
    ---@return integer released bytes handed back to the producer
    function self:release()
        if self.unreleased == 0 then return 0 end
        local n = self.unreleased
        barrier()
        ring.tail[0] = self.tail
        self.unreleased = 0
        return n
    end

    -- Block until a message arrives or the timeout expires. Returns the
    -- message, or nil on timeout.
    --
    -- The waiter count is published BEFORE the final poll, and the sequence
    -- word is sampled before sleeping. Both orderings are load-bearing:
    --
    --   * a producer that does not see the count will not send a wake, so
    --     the count must be visible before this thread commits to sleeping;
    --   * if the producer publishes between the sample and the sleep, the
    --     sequence no longer matches and the kernel returns immediately
    --     instead of sleeping on an already-delivered message.
    --
    -- Getting either wrong is a lost wakeup: a hang that only ever appears
    -- under real concurrency.
    ---@param timeout_ns integer? nanoseconds to block for; 0 when omitted
    ---@return string? message nil on timeout
    ---@return string? reason set when there is no blocking primitive
    function self:wait(timeout_ns)
        local message = self:poll()
        if message then return message end
        if not wait then return nil, "no blocking primitive available" end
        -- Hand back space before sleeping: a consumer that blocks while
        -- holding a batch unreleased can deadlock a producer waiting for
        -- room in the very ring it is about to sleep on.
        self:release()
        ring.waiters[0] = tonumber(ring.waiters[0]) + 1
        local expected = tonumber(ring.seq[0])
        message = self:poll()
        if not message then
            wait(ring.seq_address, expected, timeout_ns or 0)
            message = self:poll()
        end
        ring.waiters[0] = tonumber(ring.waiters[0]) - 1
        return message
    end

    ---@return integer bytes published and not yet polled
    function self:pending() return (tonumber(ring.head[0]) - self.tail) % U32 end
    return self
end

return M
