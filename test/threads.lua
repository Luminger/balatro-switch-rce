-- The raw native-thread ledger.
--
-- Spawning a kernel thread is hardware-only, but everything that decides
-- WHETHER and HOW is injected: the svc calls and the scratch memory are
-- fakes here, so the lifecycle - borrow scheduling, create, pin, start,
-- join, close, account - is checked offline, which is where a rule like
-- "a thread that will not join keeps its stack anchored" is worth checking.
---@param T table test runner
---@param H table harness
---@return nil
return function(T, H)
    local check = T.check
    local threads = require("launcher.threads")

    -- A fake kernel over fake memory. Memory is a plain Lua table of words;
    -- create hands out ascending handles and writes them through the
    -- out-pointer, exactly as the svc veneer does.
    ---@param script table?
    ---@return table native
    ---@return table mem
    ---@return table state
    local function fake(script)
        script = script or {}
        local words = {}
        local state = {created = {}, started = {}, pinned = {}, waited = {},
                       closed = {}, next_handle = 0x100, next_alloc = 0x4000000}
        local mem = {
            -- Page-aligned, like launcher.mem: svcCreateThread needs a
            -- page-aligned stack, which threads.lua relies on mem for.
            ---@param bytes integer
            ---@return table block
            zeroed = function(bytes)
                local address = state.next_alloc
                local total = bytes + 0x2000
                state.next_alloc = address + total + (0x1000 - total % 0x1000) % 0x1000
                return {address = address, bytes = bytes}
            end,
            ---@param address integer
            ---@return integer
            r32 = function(address) return words[address] or 0 end,
            ---@param address integer
            ---@return integer
            r64 = function(address) return words[address] or 0 end,
            ---@param address integer
            ---@param value integer
            ---@return nil
            w32 = function(address, value) words[address] = value end,
            ---@param address integer
            ---@param value integer
            ---@return nil
            w64 = function(address, value) words[address] = value end,
        }
        local native = {
            ---@param out integer
            ---@param entry integer
            ---@param arg integer
            ---@param stack_top integer
            ---@param priority integer
            ---@param core integer
            ---@return integer
            create = function(out, entry, arg, stack_top, priority, core)
                state.created[#state.created + 1] =
                    {entry = entry, arg = arg, stack_top = stack_top,
                     priority = priority, core = core}
                if script.create_result and script.create_result ~= 0 then
                    return script.create_result
                end
                local handle = script.zero_handle and 0 or state.next_handle
                state.next_handle = state.next_handle + 1
                words[out] = handle
                return 0
            end,
            ---@param handle integer
            ---@return integer
            start = function(handle)
                state.started[#state.started + 1] = handle
                return script.start_result or 0
            end,
            ---@param handle integer
            ---@param ideal integer
            ---@param mask integer
            ---@return integer
            set_core_mask = function(handle, ideal, mask)
                state.pinned[#state.pinned + 1] = {handle = handle, ideal = ideal, mask = mask}
                return script.pin_result or 0
            end,
            ---@param out_index integer
            ---@param handles integer
            ---@param count integer
            ---@param timeout integer
            ---@return integer
            wait_sync = function(out_index, handles, count, timeout)
                state.waited[#state.waited + 1] = {handles = handles, count = count, timeout = timeout}
                return script.wait_result or 0
            end,
            ---@param handle integer
            ---@return integer
            close = function(handle) state.closed[#state.closed + 1] = handle; return 0 end,
            ---@param out integer
            ---@param handle integer
            ---@return integer
            get_priority = function(out, handle)
                words[out] = script.priority or 20
                return script.priority_result or 0
            end,
            ---@param out_core integer
            ---@param out_mask integer
            ---@param handle integer
            ---@return integer
            get_core_mask = function(out_core, out_mask, handle)
                words[out_core] = script.ideal or 1
                words[out_mask] = script.mask or 0x3f
                return script.mask_result or 0
            end,
        }
        return native, mem, state
    end

    local gadgets = {frame_longjmp = 0x5000, svc_exit_thread = 0x5400}

    -- ----------------------------------------------------- scheduling
    local native, mem = fake({priority = 20, ideal = 2, mask = 0x3f})
    local scheduling = assert(threads.scheduling(native, mem))
    check("scheduling borrows the current thread's priority and ideal core",
          scheduling.priority == 20 and scheduling.core == 2)
    local no_ideal = threads.scheduling(fake({priority = 20, ideal = 0xffffffff, mask = 0x3c}))
    check("no ideal core resolves to the lowest the mask permits",
          no_ideal.core == 2)
    local refused = select(2, threads.scheduling(fake({priority_result = 0x44})))
    check("a refused GetThreadPriority is reported",
          tostring(refused):find("GetThreadPriority", 1, true))

    -- --------------------------------------------------------- spawning
    local n, m, state = fake({priority = 20, ideal = 1, mask = 0x3f})
    local sched = assert(threads.scheduling(n, m))
    local ledger = threads.new(n, m, gadgets, sched)
    local one = assert(ledger:spawn(0x40000000, "worker"))
    check("create enters at longjmp with the frame as its argument",
          state.created[1].entry == gadgets.frame_longjmp
          and state.created[1].arg == 0x40000000)
    check("the thread is pinned to the wave's core before it starts",
          state.pinned[1].handle == one.handle and state.pinned[1].mask == 2 ^ 1
          and state.started[1] == one.handle
          and #state.pinned == 1 and #state.started == 1)
    check("the ledger holds it live with the borrowed priority",
          one.priority == 20 and ledger:count() == 1
          and select(1, ledger:report().balanced) == false)
    local two = assert(ledger:spawn(0x40010000, "worker2"))
    check("the next thread gets the next priority up for a deterministic order",
          two.priority == 21)

    -- stacks are page-aligned, distinct, and the stack TOP is handed to create
    check("each thread is created on its own stack top",
          state.created[1].stack_top ~= state.created[2].stack_top
          and state.created[1].stack_top % 0x1000 == 0)

    -- ----------------------------------------------------------- joining
    assert(ledger:join(one))
    check("join waits on the handle then closes it",
          state.waited[1].count == 1 and state.closed[1] == 0x100
          and one.joined == true and one.handle == 0)
    assert(ledger:join(two))
    check("the ledger balances once every thread is joined",
          ledger:report().balanced and ledger:count() == 0)

    -- -------------------------------------------------------- failures
    local fn, fm, fstate = fake({priority = 20, ideal = 1, mask = 0x3f, create_result = 0x59})
    local fl = threads.new(fn, fm, gadgets, assert(threads.scheduling(fn, fm)))
    local bad, why = fl:spawn(0x40000000)
    check("a failed create is reported and counted, nothing started",
          bad == nil and tostring(why):find("svcCreateThread", 1, true)
          and fl:report().failed == 1 and #fstate.started == 0)

    local pn, pm = fake({priority = 20, ideal = 1, mask = 0x3f, pin_result = 0x60})
    local pl = threads.new(pn, pm, gadgets, assert(threads.scheduling(pn, pm)))
    local pinbad, pinwhy = pl:spawn(0x40000000)
    check("a failed pin closes the handle and never starts the thread",
          pinbad == nil and tostring(pinwhy):find("SetThreadCoreMask", 1, true))

    local wn, wm = fake({priority = 20, ideal = 1, mask = 0x3f, wait_result = 0xea01})
    local wl = threads.new(wn, wm, gadgets, assert(threads.scheduling(wn, wm)))
    local held = assert(wl:spawn(0x40000000))
    local joined, joinwhy = wl:join(held)
    check("a join that times out keeps the thread owned, not freed",
          joined == false and tostring(joinwhy):find("WaitSynchronization", 1, true)
          and wl:count() == 1 and held.handle ~= 0)
    check("join_all reports a thread that would not exit",
          select(2, wl:join_all()) ~= nil)

    -- ------------------------------------------------- gadget resolution
    local ffi = require("ffi")
    local registry = require("launcher.offsets")
    local profile = registry.by_id("balatro-1.0.1o")
    local resolved = assert(threads.gadgets(ffi, {sdk_base = 0x40000000, off = profile.sdk}))
    check("every thread gadget resolves to its profiled address",
          resolved.svc_create_thread == 0x40000000 + profile.sdk.svc_create_thread
          and resolved.frame_longjmp == 0x40000000 + profile.sdk.frame_longjmp)
    local omitted = setmetatable({svc_create_thread = false}, {__index = profile.sdk})
    local absent, absent_why = threads.gadgets(ffi, {sdk_base = 0x40000000, off = omitted})
    check("an undeclared svc stub refuses the whole set",
          absent == nil and tostring(absent_why):find("svc_create_thread", 1, true))
    check("an unresolved image is refused", threads.gadgets(ffi, {}) == nil)
end
