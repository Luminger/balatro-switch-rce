-- launcher.lock: two-party mutual exclusion without atomics.
--
-- Real concurrency cannot be reproduced offline, so what is checked here
-- is the protocol itself: the exact sequence of loads and stores
-- Peterson's algorithm depends on, including the barrier placement, since
-- getting that wrong lets both threads in and the failure would only ever
-- appear on hardware - as a crash inside PhysFS, which is what prompted
-- this module.
--
-- The other party is simulated by writing its words directly, which is
-- precisely what it would be doing.
---@param T table test harness
---@param H table test host
---@return nil
return function(T, H)
    local ffi = require("ffi")
    local lock = require("launcher.lock")

    ---@return table aligned region
    local function region()
        local buf = ffi.new("uint8_t[?]", lock.SIZE + 64)
        local raw = tonumber(ffi.cast("uintptr_t", buf))
        local base = raw + ((64 - raw % 64) % 64)
        return {address = base, size = lock.SIZE, buf = buf}
    end
    ---@param r table region
    ---@param off integer offset
    ---@return cdata word pointer
    local function word(r, off)
        return ffi.cast("uint32_t *", ffi.cast("uintptr_t", r.address + off))
    end
    local FLAG0, FLAG1, TURN = 0, 64, 128

    T.check("the two parties must differ, and are checked",
            not pcall(lock.new, ffi, region(), 2))
    T.check("a region too small for the lock is refused",
            not pcall(lock.new, ffi, {address = 64, size = 8}, 0))

    -- Uncontended: take it, see the words, release it.
    do
        local r = region()
        local events = {}
        local l = lock.new(ffi, r, lock.PARTY_MAIN,
                           ---@return nil
                           {barrier = function() events[#events+1] = "barrier" end})
        l:reset()
        T.check("a fresh lock is free",
                word(r, FLAG0)[0] == 0 and word(r, FLAG1)[0] == 0)
        T.check("acquiring an uncontended lock succeeds", l:acquire() == true)
        T.check("holding is announced to the other party", word(r, FLAG0)[0] == 1)
        T.check("the turn is offered away, not claimed",
                word(r, TURN)[0] == lock.PARTY_WORKER)
        -- The store-then-load barrier is the algorithm. One acquire, one
        -- barrier, before any decision is made.
        T.check("acquire barriers between announcing and checking",
                #events == 1 and events[1] == "barrier")
        T.check("the lock knows it is held", l.held == true)

        events = {}
        l:release()
        T.check("release barriers before letting the other party in",
                #events == 1 and events[1] == "barrier")
        T.check("releasing clears the flag", word(r, FLAG0)[0] == 0)
        T.check("the lock knows it is free", l.held == false)
    end

    -- Contended: the other party holds it and the turn is theirs.
    do
        local r = region()
        local l = lock.new(ffi, r, lock.PARTY_MAIN)
        l:reset()
        word(r, FLAG1)[0] = 1              -- the worker wants in
        local now = 0
        ---@return number time
        local clock = function() now = now + 0.01 return now end
        -- Our acquire sets turn to the OTHER party, so we must wait.
        T.check("a held lock with the turn against us times out",
                l:acquire(0.05, clock) == false)
        T.check("a refused acquire withdraws our claim, it does not linger",
                word(r, FLAG0)[0] == 0)
        T.check("contention is counted", l.contended == 1)
    end

    -- The other party releases while we wait: we must then get in.
    do
        local r = region()
        local l = lock.new(ffi, r, lock.PARTY_MAIN)
        l:reset()
        word(r, FLAG1)[0] = 1
        local spins = 0
        ---@return number time
        local got = l:acquire(10, function()
            spins = spins + 1
            if spins == 3 then word(r, FLAG1)[0] = 0 end  -- the worker leaves
            return spins * 0.001
        end)
        T.check("we get in once the other party releases", got == true)
        T.check("we waited rather than barging in", spins >= 3)
    end

    -- Peterson's tie-break: both flags are up, and the turn decides.
    --
    -- acquire() always hands the turn AWAY, so the tie is broken by the
    -- other party doing the same thing: whoever stores last loses, which
    -- is what stops both from entering and what stops both from waiting.
    do
        local r = region()
        local l = lock.new(ffi, r, lock.PARTY_MAIN)
        l:reset()
        word(r, FLAG1)[0] = 1           -- the worker wants in too
        local now, spins = 0, 0
        ---@return number time
        local got = l:acquire(1, function()
            spins = spins + 1
            -- Mid-spin the worker runs its own acquire, which hands the
            -- turn to us. That is the moment we are allowed in.
            if spins == 4 then word(r, TURN)[0] = lock.PARTY_MAIN end
            now = now + 0.001
            return now
        end)
        T.check("with both flags up, the turn lets exactly one in",
                got == true and spins >= 4)
        T.check("the other party is still flagged, so this really was a tie",
                word(r, FLAG1)[0] == 1)
        l:release()
    end

    -- guard(): the lock is released even when the guarded code raises,
    -- or a single failure would wedge the filesystem for good.
    do
        local r = region()
        local l = lock.new(ffi, r, lock.PARTY_MAIN)
        l:reset()
        ---@param x number input
        ---@return number doubled
        local ok, value = l:guard(function(x) return x * 2 end, nil, nil, 21)
        T.check("guard runs the function under the lock and returns its value",
                ok == true and value == 42)
        T.check("guard released the lock", word(r, FLAG0)[0] == 0)

        ---@return nil
        local ok2, why = l:guard(function() error("inside exploded") end)
        T.check("a raising function is reported, not swallowed",
                ok2 == false and tostring(why):find("exploded", 1, true) ~= nil)
        T.check("guard released the lock even after a raise",
                word(r, FLAG0)[0] == 0 and l.held == false)

        word(r, FLAG1)[0] = 1
        local now = 0
        local ran = false
        ---@return nil
        local ok3, why3 = l:guard(function() ran = true end, 0.02,
                                  ---@return number time
                                  function() now = now + 0.01 return now end)
        T.check("a function that could not take the lock does not run",
                ok3 == false and ran == false)
        T.check("the caller can tell 'never ran' from 'failed'",
                tostring(why3):find("lock timeout", 1, true) ~= nil)
    end

    -- Each party announces itself in its own word, never the other's.
    do
        local r = region()
        local a = lock.new(ffi, r, lock.PARTY_MAIN)
        local b = lock.new(ffi, r, lock.PARTY_WORKER)
        a:reset()
        a:acquire()
        T.check("party 0 writes only flag 0",
                word(r, FLAG0)[0] == 1 and word(r, FLAG1)[0] == 0)
        a:release()
        b:acquire()
        T.check("party 1 writes only flag 1",
                word(r, FLAG1)[0] == 1 and word(r, FLAG0)[0] == 0)
        T.check("party 1 offers the turn to party 0",
                word(r, TURN)[0] == lock.PARTY_MAIN)
        b:release()
    end
end
