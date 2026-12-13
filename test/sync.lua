-- launcher.sync: the native primitives behind the shared-memory transport.
--
-- The SVCs themselves cannot run offline, so what is checked here is
-- everything that decides WHETHER they run: profile RVAs and the ABI
-- declared at each entry. A wrong
-- declaration would call the right address with the wrong register layout,
-- which on hardware is a fault rather than an error return.
---@param T table test harness
---@param H table test host
---@return nil
return function(T, H)
    local ffi = require("ffi")
    local sync = require("launcher.sync")

    -- No runtime SDK text scan or per-stub opcode read is performed.

    -- Binding uses the selected profile's addresses and the kernel ABI.
    ---@param record table declarations
    ---@return table call backend
    local function fake_call(record)
        ---@param ret string return type
        ---@param args string[] argument types
        ---@param address integer native address
        ---@return function callable
        return {declare = function(ret, args, address)
            record[#record + 1] = {ret = ret, args = args, address = address}
            ---@param ... any native arguments
            ---@return integer result code
            return function(...) record.calls = (record.calls or 0) + 1
                                 record.last = {...} return 0 end
        end}
    end

    do
        local bigbase = 0x50000000
        -- Barrier and SVC addresses come directly from the selected profile.
        local registry = require("launcher.offsets")
        local sdk_off = registry.by_id("balatro-1.0.1o").sdk
        local WAIT, SIGNAL = sdk_off.svc_wait, sdk_off.svc_signal

        local record = {}
        local s, why = sync.bind(ffi, fake_call(record), {sdk_base = bigbase, off = sdk_off})
        T.check("bind succeeds on a matching image", s ~= nil, why)
        T.check("the barrier offset is reported for reuse by other threads",
                s.barrier_offset == 0x132664)
        T.check("three entry points are declared", #record == 3)

        local by_addr = {}
        for _, d in ipairs(record) do by_addr[d.address - bigbase] = d end
        T.check("the barrier is declared as a void thunk",
                by_addr[0x132664].ret == "void" and #by_addr[0x132664].args == 0)
        local w = by_addr[WAIT]
        T.check("svcWaitForAddress takes (address, type, value, timeout)",
                w.ret == "uint32_t" and #w.args == 4
                and w.args[1] == "void *" and w.args[2] == "uint32_t"
                and w.args[3] == "int64_t" and w.args[4] == "int64_t")
        local g = by_addr[SIGNAL]
        T.check("svcSignalToAddress takes (address, type, value, count)",
                g.ret == "uint32_t" and #g.args == 4
                and g.args[1] == "void *" and g.args[2] == "uint32_t"
                and g.args[3] == "int32_t" and g.args[4] == "int32_t")

        -- Arbitration constants must match the kernel's, since passing the
        -- wrong one silently waits on the wrong condition.
        T.check("wait uses WaitIfEqual", sync.WAIT_IF_EQUAL == 2)
        T.check("signal uses the plain Signal type", sync.SIGNAL == 0)

        s.wake(bigbase + 64)
        T.check("wake defaults to waking every waiter",
                record.last[4] == -1 and record.last[2] == sync.SIGNAL)
        s.wait(bigbase + 64, 7, 500)
        T.check("wait passes the sampled value and the timeout",
                record.last[2] == sync.WAIT_IF_EQUAL and record.last[3] == 7
                and record.last[4] == 500)
        s.barrier()
        T.check("the barrier is callable with no arguments", record.calls >= 3)

        local record2 = {}
        local s2 = sync.bind(ffi, fake_call(record2),
                             {sdk_base = bigbase, off = sdk_off})
        T.check("another binding reads the same profiled barrier offset",
                s2 and s2.barrier_offset == sdk_off.barrier)
    end

    -- A selected profile that lacks a required SVC refuses before any
    -- native callable is constructed. No individual opcode is compared.
    do
        local registry = require("launcher.offsets")
        local sdk_off = registry.by_id("balatro-1.0.1o").sdk
        local missing_signal = setmetatable({svc_signal=false},{__index=sdk_off})
        local record = {}
        local s, why = sync.bind(ffi, fake_call(record),
            {sdk_base=0x50000000,off=missing_signal})
        T.check("an undeclared SVC stub refuses the bind",
                s==nil and tostring(why):find("svc_signal",1,true))
        T.check("no native callable was declared before refusal",#record==0)

        local missing_barrier=setmetatable({barrier=false},{__index=sdk_off})
        local s2,why2=sync.bind(ffi,fake_call({}),
            {sdk_base=0x50000000,off=missing_barrier})
        T.check("missing profiled barrier refuses the bind",
                s2==nil and tostring(why2):find("barrier",1,true))
    end

    T.check("bind needs a resolved image",
            ---@return nil
            not pcall(sync.bind, ffi, {declare = function() end}, {}))

    -- The arbiter reports timeout and already-changed as ordinary
    -- outcomes; treating them as failures would turn every idle wait into
    -- a logged error.
    T.check("a wake is a normal wait result",
            sync.normal_wait_result(sync.RESULT_OK))
    T.check("a timeout is a normal wait result",
            sync.normal_wait_result(sync.RESULT_TIMEDOUT))
    -- Both codes are what the console actually returned: 0xea01 for a
    -- 50 ms timeout and 0xfa01 for a value that no longer matched.
    T.check("the measured timeout code is the one we treat as a timeout",
            sync.RESULT_TIMEDOUT == 0xea01)
    T.check("the measured already-changed code is 0xfa01",
            sync.RESULT_INVALID_STATE == 0xfa01)
    T.check("an already-changed value is a normal wait result",
            sync.normal_wait_result(sync.RESULT_INVALID_STATE))
    T.check("an unexpected Result is not normal",
            not sync.normal_wait_result(0x1234))


    -- An unrecognized image cannot borrow a supported profile's stubs.
    do
        local registry = require("launcher.offsets")
        T.check("no runtime barrier scanner remains",sync.find_barrier == nil)
        T.check("Balatro o declares its barrier RVA",
                registry.by_id("balatro-1.0.1o").sdk.barrier == 0x132664)
        local unsupported = {sdk_base=0x1000,off={}}
        local stubs, why = sync.stubs_for(unsupported)
        T.check("an image without stubs resolves none", stubs == nil
                and tostring(why):find("declares no", 1, true) ~= nil)
        local record = {}
        local s, bind_why = sync.bind(ffi,fake_call(record),unsupported)
        T.check("the bind refuses before declaring any native callable",
                s==nil and tostring(bind_why):find("declares no",1,true)
                and #record==0)
    end
end
