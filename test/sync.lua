-- launcher.sync: the native primitives behind the shared-memory transport.
--
-- The SVCs themselves cannot run offline, so what is checked here is
-- everything that decides WHETHER they run: the instruction-word scan, the
-- byte gates, and the ABI each entry point is declared with. A wrong
-- declaration would call the right address with the wrong register layout,
-- which on hardware is a fault rather than an error return.
return function(T, H)
    local ffi = require("ffi")
    local sync = require("launcher.sync")

    -- A stand-in image: a scratch buffer we can plant gadgets in.
    local SIZE = 0x4000
    local function image()
        local buf = ffi.new("uint8_t[?]", SIZE)
        local base = tonumber(ffi.cast("uintptr_t", buf))
        return buf, base
    end
    local function put_hex(buf, offset, hex)
        for i = 1, #hex, 2 do
            buf[offset + (i - 1) / 2] = tonumber(hex:sub(i, i + 1), 16)
        end
    end

    -- The barrier gadget is found by instruction word, not by a hardcoded
    -- address: its position is a compiler artefact and carries no meaning.
    do
        local buf, base = image()
        T.check("no gadget in a blank image",
                sync.find_barrier(ffi, base, SIZE) == nil)
        put_hex(buf, 0x800, "bf3b03d5c0035fd6") -- dmb ish ; ret
        T.check("the dmb ish; ret pair is located",
                sync.find_barrier(ffi, base, SIZE) == 0x800)

        -- A dmb that is not followed by ret is somebody else's code.
        local buf2, base2 = image()
        put_hex(buf2, 0x400, "bf3b03d5" .. "1f2003d5") -- dmb ish ; nop
        T.check("a dmb without a following ret is not a gadget",
                sync.find_barrier(ffi, base2, SIZE) == nil)

        -- A bare ret is not one either.
        local buf3, base3 = image()
        put_hex(buf3, 0x400, "c0035fd6")
        T.check("a bare ret is not a gadget",
                sync.find_barrier(ffi, base3, SIZE) == nil)
    end

    -- Binding: every entry point is gated on its exact bytes first, and
    -- declared with the ABI the kernel expects.
    local function fake_call(record)
        return {declare = function(ret, args, address)
            record[#record + 1] = {ret = ret, args = args, address = address}
            return function(...) record.calls = (record.calls or 0) + 1
                                 record.last = {...} return 0 end
        end}
    end

    do
        local buf, base = image()
        put_hex(buf, 0x800, "bf3b03d5c0035fd6")
        -- The real stub offsets are far beyond this scratch image, so the
        -- gate must be given somewhere to look: plant them where sync
        -- expects, in a buffer big enough to hold them.
        local big = ffi.new("uint8_t[?]", 0x170000)
        local bigbase = tonumber(ffi.cast("uintptr_t", big))
        put_hex(big, 0x132664, "bf3b03d5c0035fd6")
        -- Addresses come from the image profile, accepted bytes from the
        -- signature library, so the test plants exactly what a real 1.0.1o
        -- image would carry.
        local registry = require("launcher.offsets")
        local sdk_off = registry.by_id("balatro-1.0.1o").sdk
        local WAIT, SIGNAL = sdk_off.svc_wait, sdk_off.svc_signal
        put_hex(big, WAIT, registry.signature("svc_wait")[1])
        put_hex(big, SIGNAL, registry.signature("svc_signal")[1])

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

        -- Reusing a known offset skips the scan, so each worker does not
        -- walk the whole image again.
        local record2 = {}
        local s2 = sync.bind(ffi, fake_call(record2), {sdk_base = bigbase, off = sdk_off},
                             {barrier_offset = 0x132664})
        T.check("a known barrier offset is reused", s2 and s2.barrier_offset == 0x132664)
    end

    -- A byte gate that fails must refuse, never call.
    do
        local big = ffi.new("uint8_t[?]", 0x170000)
        local bigbase = tonumber(ffi.cast("uintptr_t", big))
        put_hex(big, 0x132664, "bf3b03d5c0035fd6")
        local registry = require("launcher.offsets")
        local sdk_off = registry.by_id("balatro-1.0.1o").sdk
        put_hex(big, sdk_off.svc_wait, registry.signature("svc_wait")[1])
        put_hex(big, sdk_off.svc_signal, "0000000000000000")
        local record = {}
        local s, why = sync.bind(ffi, fake_call(record), {sdk_base = bigbase, off = sdk_off},
                                 {barrier_offset = 0x132664})
        T.check("a mismatched SVC stub refuses the bind", s == nil)
        T.check("the refusal names the failing stub",
                tostring(why):find("signal", 1, true) ~= nil)
        T.check("nothing was declared before the gate failed", #record == 0)

        local s2, why2 = sync.bind(ffi, fake_call({}), {sdk_base = bigbase, off = sdk_off},
                                   {barrier_offset = 0x1000})
        T.check("a wrong barrier offset refuses the bind", s2 == nil
                and tostring(why2):find("barrier", 1, true) ~= nil)
    end

    T.check("bind needs a resolved image",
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


    -- The 1.0.1f stubs and bounded barrier were read from the live SDK.
    do
        local registry = require("launcher.offsets")
        local f_off = registry.by_id("balatro-1.0.1f").sdk
        T.check("1.0.1f declares its byte-verified SVC stubs",
                f_off.svc_wait == 0x15f2d8 and f_off.svc_signal == 0x15f2e0)
        -- An unbounded scan is how the removed MOD0 page walk used to crash;
        -- the limit must come from the image's own profile.
        T.check("a scan without an explicit limit is refused",
                select(1, pcall(sync.find_barrier, ffi, 0x1000)) == false)
        T.check("1.0.1f declares its SDK text extent as the scan limit",
                f_off.sdk_scan_limit == 0x5e78e0)
        -- The limit is the SDK module's text extent, so every entry point a
        -- wave emits has to sit inside it. It used to be the barrier scan's
        -- bound (0x160000), which left memcpy and the frame gadgets out.
        T.check("1.0.1f's text extent covers memcpy and the frame gadgets",
                f_off.memcpy < f_off.sdk_scan_limit and
                f_off.frame_longjmp + 60 <= f_off.sdk_scan_limit and
                f_off.memcpy > 0x160000,
                ("memcpy=%s frame_longjmp=%s"):format(
                    tostring(f_off.memcpy), tostring(f_off.frame_longjmp)))
        local stubs, why = sync.stubs_for({sdk_base = 0x1000, off = f_off})
        T.check("1.0.1f resolves its own SVC stubs", stubs ~= nil, why)
        local big = ffi.new("uint8_t[?]", f_off.sdk_scan_limit + 16)
        local base = tonumber(ffi.cast("uintptr_t", big))
        put_hex(big, 0x12b004, "bf3b03d5c0035fd6")
        put_hex(big, f_off.svc_wait, registry.signature("svc_wait")[1])
        put_hex(big, f_off.svc_signal, registry.signature("svc_signal")[1])
        local record = {}
        local s, bind_why = sync.bind(ffi, fake_call(record), {sdk_base = base, off = f_off})
        T.check("1.0.1f binds only gated local primitives",
                s ~= nil and s.barrier_offset == 0x12b004 and #record == 3,
                bind_why)
        put_hex(big, f_off.svc_signal, "0000000000000000")
        local bad = sync.bind(ffi, fake_call({}), {sdk_base = base, off = f_off},
                              {barrier_offset = 0x12b004})
        T.check("1.0.1f still refuses a mismatched signal stub", bad == nil)
    end
end
