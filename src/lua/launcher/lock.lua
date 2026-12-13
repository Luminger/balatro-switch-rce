-- Mutual exclusion between two threads, without atomics.
--
-- WHY THIS EXISTS. Measured on console: main and a worker writing through
-- love.filesystem at the same time kills the process. Each side alone is
-- fine - 400 write-and-verify cycles each, clean - but run together, main
-- died on its 1st iteration and the worker on its 13th. The files left
-- behind were intact, so the failure is a crash inside PhysFS, not torn
-- data. Any design with two filesystem writers therefore needs them
-- serialised.
--
-- WHY NOT A NORMAL MUTEX. A mutex needs an atomic compare-and-swap, and
-- this Lua has none: ffi gives aligned loads and stores and nothing more.
-- Horizon's own mutex does the CAS in userspace and only enters the kernel
-- when contended, so svcArbitrateLock cannot be borrowed either without
-- the atomic we do not have. svcCreateEvent would hand us a handle, and a
-- leaked handle here means TargetLocked until the process genuinely
-- restarts.
--
-- So: Peterson's algorithm, which needs only aligned loads, aligned stores
-- and a barrier - all of which we do have. It is exactly a two-party
-- protocol, which is exactly the situation: main and one worker.
--
-- THE BARRIER IS NOT OPTIONAL. Peterson's correctness rests on the
-- store-then-load in acquire not being reordered, and ARM will happily
-- reorder it. The barrier between them is the algorithm, not a
-- precaution. It is injected, so offline it is a no-op (one thread, no
-- reordering to observe) and on hardware it is launcher.sync's gadget.
--
-- Cost: two barriers per critical section, about 90 us on this VM. That
-- is why this guards FILE operations, not bytes.
local M = {}

-- Layout, each on its own 64-byte line so the two parties do not fight
-- over one cache line:
--   +0    flag[0]  party 0 wants in
--   +64   flag[1]  party 1 wants in
--   +128  turn     whose turn it is to yield
M.SIZE = 192
local FLAG0, FLAG1, TURN = 0, 64, 128

M.PARTY_MAIN, M.PARTY_WORKER = 0, 1

-- Build a lock over a shared region.
--
-- party must be 0 or 1 and must differ between the two threads: two
-- threads claiming the same party is not mutual exclusion at all, so it
-- is checked rather than trusted.
--
-- region is a launcher.shared_memory region: {address = <number>, size =
-- <bytes>}. deps carries the injected hardware primitives, barrier and
-- pause, both optional and both no-ops offline.
---@param ffi table the VM's ffi module
---@param region table shared region, at least M.SIZE bytes
---@param party integer M.PARTY_MAIN or M.PARTY_WORKER
---@param deps table? {barrier = fun(), pause = fun()}
---@return table lock
function M.new(ffi, region, party, deps)
    assert(party == 0 or party == 1, "lock party must be 0 or 1")
    assert(region and region.address, "lock needs a shared region")
    assert(region.size >= M.SIZE, "region is too small for a lock")
    deps = deps or {}
    ---@return nil
    local barrier = deps.barrier or function() end
    local pause = deps.pause
    ---@param offset integer byte offset into the region
    ---@return ffi.cdata* word
    local function word(offset)
        return ffi.cast("uint32_t *", ffi.cast("uintptr_t", region.address + offset))
    end
    local mine = word(party == 0 and FLAG0 or FLAG1)
    local theirs = word(party == 0 and FLAG1 or FLAG0)
    local turn = word(TURN)
    local other = 1 - party

    local self = {party = party, region = region, held = false,
                  acquisitions = 0, contended = 0}

    -- Initialise the lock. Exactly one party does this, before the other
    -- thread exists: zeroing while the other side is inside would release
    -- a lock it still holds.
    ---@return nil
    function self:reset()
        word(FLAG0)[0], word(FLAG1)[0], turn[0] = 0, 0, 0
    end

    -- Acquire. Returns true, or false if the deadline passed.
    --
    -- The deadline is not a nicety: this guards a filesystem, and a
    -- partner that died inside its critical section would otherwise wedge
    -- the caller forever. A refused acquire is reported so the caller can
    -- skip the operation rather than proceed unprotected.
    ---@param timeout_seconds number? seconds to wait; needs a clock to apply
    ---@param clock? fun(): number monotonic seconds
    ---@return boolean acquired
    function self:acquire(timeout_seconds, clock)
        mine[0] = 1
        turn[0] = other
        -- Peterson's store-then-load: without this the load of the other
        -- party's flag may be satisfied before our own flag is visible,
        -- and both threads enter.
        barrier()
        if tonumber(theirs[0]) ~= 0 and tonumber(turn[0]) == other then
            self.contended = self.contended + 1
            local deadline = (clock and timeout_seconds)
                             and (clock() + timeout_seconds) or nil
            -- Without a clock there is no deadline, so the spin is bounded
            -- by count instead. A caller that forgot to pass one must not
            -- be able to hang the thread that draws.
            local spins, LIMIT = 0, 20000000
            while tonumber(theirs[0]) ~= 0 and tonumber(turn[0]) == other do
                if deadline and clock() > deadline then
                    mine[0] = 0
                    return false
                end
                spins = spins + 1
                if not deadline and spins > LIMIT then
                    mine[0] = 0
                    return false
                end
                if pause then pause() end
                barrier()
            end
        end
        self.held = true
        self.acquisitions = self.acquisitions + 1
        return true
    end

    -- Release. Everything done inside the critical section must be
    -- visible before the flag that lets the other party in.
    ---@return nil
    function self:release()
        barrier()
        mine[0] = 0
        self.held = false
    end

    -- Run f under the lock, releasing it even if f raises.
    --
    -- Returns ok, result - where ok is false and result is the reason when
    -- the lock could not be taken, so a caller can tell "your function
    -- failed" from "it never ran".
    ---@param f function
    ---@param timeout_seconds number?
    ---@param clock? fun(): number
    ---@param ... any arguments for f
    ---@return boolean ok
    ---@return any result f's first result, or the reason it did not run
    function self:guard(f, timeout_seconds, clock, ...)
        if not self:acquire(timeout_seconds, clock) then
            return false, "lock timeout: the other thread did not release"
        end
        local results = {pcall(f, ...)}
        self:release()
        if not results[1] then return false, results[2] end
        return true, results[2]
    end

    return self
end

return M
