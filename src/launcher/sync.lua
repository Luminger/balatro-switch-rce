-- Hardware primitives for cross-thread synchronisation: a memory barrier
-- and the kernel's address arbiter.
--
-- launcher.cross_thread needs three things that Lua cannot express:
--
--   barrier()                 make prior stores visible before later ones
--   wake(address, count)      wake threads blocked on an address
--   wait(address, value, ns)  block on an address while it still reads value
--
-- All three come from the exact title image, byte-gated like every other
-- native entry point here: a mismatch refuses rather than calls.
--
-- WHY THE ADDRESS ARBITER AND NOT AN EVENT OBJECT. svcCreateEvent hands
-- back handles, and a leaked handle in this project means a service-level
-- TargetLocked that survives until the process genuinely restarts. The
-- arbiter signals on a plain address in memory we already own: there is
-- nothing to create, nothing to close, and nothing to leak. A thread that
-- dies mid-wait leaves no residue.
--
-- The barrier is a `dmb ish; ret` pair found in the SDK text rather than a
-- syscall. A syscall would also order memory, but it costs a kernel round
-- trip on every publish, which would defeat the point of a shared-memory
-- transport. The scan below locates the gadget at runtime and verifies the
-- instruction bytes before it is ever called.
local M = {}

-- AArch64 encodings, matched as whole instruction words.
local DMB_ISH, RET = 0xd5033bbf, 0xd65f03c0

-- svcWaitForAddress / svcSignalToAddress stubs: `svc #n; ret`.
-- Offsets are from the recovered 1.0.1o SDK image; the bytes are checked
-- against the live image before use, so a wrong offset cannot execute.
M.STUBS = {
    wait = {offset = 0x168d1c, bytes = "810600d4c0035fd6", svc = 0x34},
    signal = {offset = 0x168d24, bytes = "a10600d4c0035fd6", svc = 0x35},
}

-- Arbitration types for svcWaitForAddress.
M.WAIT_IF_LESS_THAN = 0
M.DECREMENT_AND_WAIT_IF_LESS_THAN = 1
M.WAIT_IF_EQUAL = 2

-- Signal types for svcSignalToAddress.
M.SIGNAL = 0
M.SIGNAL_AND_INCREMENT_IF_EQUAL = 1
M.SIGNAL_AND_MODIFY_BY_WAITING_COUNT_IF_EQUAL = 2

-- Search the image for `dmb ish; ret`. The address is not hardcoded
-- because this is an ordinary compiler-emitted sequence whose position
-- carries no meaning; what matters is that the two words are exactly
-- these, which is verified here and again at bind time.
function M.find_barrier(ffi, sdk_base, limit)
    assert(ffi and sdk_base, "find_barrier needs ffi and the sdk base")
    limit = limit or 0x601a40
    local words = ffi.cast("const uint32_t *", ffi.cast("uintptr_t", sdk_base))
    for i = 0, (limit / 4) - 2 do
        if words[i] == DMB_ISH and words[i + 1] == RET then
            return i * 4
        end
    end
    return nil, "no dmb ish; ret sequence in the image"
end

local function gate(ffi, address, want_hex)
    local p = ffi.cast("const uint8_t *", ffi.cast("uintptr_t", address))
    local got = {}
    for i = 0, (#want_hex / 2) - 1 do got[#got + 1] = ("%02x"):format(tonumber(p[i])) end
    got = table.concat(got)
    if got ~= want_hex then
        return nil, ("byte gate failed: %s, expected %s"):format(got, want_hex)
    end
    return true
end

-- Bind the primitives.
--
-- call  : a launcher.native api (declare)
-- ffi   : the VM's ffi module
-- info  : {sdk_base=...}
-- opts.barrier_offset : reuse an offset already found by another thread,
--                       so each worker does not rescan the image
--
-- Returns {barrier=fn, wake=fn, wait=fn, barrier_offset=n} or nil, why.
function M.bind(ffi, call, info, opts)
    opts = opts or {}
    assert(ffi and call and info and info.sdk_base, "sync.bind needs ffi, call and info")
    local base = info.sdk_base

    local offset = opts.barrier_offset
    if not offset then
        local found, why = M.find_barrier(ffi, base)
        if not found then return nil, why end
        offset = found
    end
    local ok, why = gate(ffi, base + offset, "bf3b03d5c0035fd6")
    if not ok then return nil, "barrier gadget: " .. tostring(why) end
    for name, stub in pairs(M.STUBS) do
        ok, why = gate(ffi, base + stub.offset, stub.bytes)
        if not ok then return nil, name .. " stub: " .. tostring(why) end
    end

    local barrier_fn = call.declare("void", {}, base + offset)
    -- Result svcWaitForAddress(void *address, u32 type, s64 value, s64 ns)
    local wait_fn = call.declare("uint32_t",
        {"void *", "uint32_t", "int64_t", "int64_t"},
        base + M.STUBS.wait.offset)
    -- Result svcSignalToAddress(void *address, u32 type, s32 value, s32 count)
    local signal_fn = call.declare("uint32_t",
        {"void *", "uint32_t", "int32_t", "int32_t"},
        base + M.STUBS.signal.offset)

    local function as_ptr(address)
        return ffi.cast("void *", ffi.cast("uintptr_t", address))
    end

    local self = {barrier_offset = offset}

    function self.barrier() barrier_fn() end

    -- Wake up to `count` waiters. Count -1 means all of them; the kernel
    -- treats "nobody is waiting" as success, so the fast path costs one
    -- syscall and nothing else.
    function self.wake(address, count)
        return tonumber(signal_fn(as_ptr(address), M.SIGNAL, 0, count or -1))
    end

    -- Block while *address still equals `value`. A mismatch returns
    -- immediately: that is the race-free part of the protocol, and it is
    -- why the caller must sample the word before its final check.
    --
    -- Returns the raw Result. 0 is a wake, 0xea01 is a timeout and
    -- 0xfa01 is "the value had already changed" - all three are normal.
    -- Those two codes are measured on hardware, not guessed: kernel
    -- module 1, descriptions 117 (TimedOut) and 125 (InvalidState).
    function self.wait(address, value, timeout_ns)
        return tonumber(wait_fn(as_ptr(address), M.WAIT_IF_EQUAL,
                                value, timeout_ns or 0))
    end

    return self
end

-- Results the arbiter returns that are not errors.
M.RESULT_OK = 0
M.RESULT_TIMEDOUT = 0xea01       -- kernel description 117, measured
M.RESULT_INVALID_STATE = 0xfa01  -- kernel description 125, measured

function M.normal_wait_result(rc)
    return rc == M.RESULT_OK or rc == M.RESULT_TIMEDOUT
        or rc == M.RESULT_INVALID_STATE
end

return M
