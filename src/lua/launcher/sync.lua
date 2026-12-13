-- Hardware primitives for cross-thread synchronisation: a memory barrier
-- and the kernel's address arbiter.
--
-- launcher.cross_thread needs three things that Lua cannot express:
--
--   barrier()                 make prior stores visible before later ones
--   wake(address, count)      wake threads blocked on an address
--   wait(address, value, ns)  block on an address while it still reads value
--
-- All three use offsets from the profile chosen by resolve.lua. Unknown
-- main/SDK images refuse centrally, before a worker can bind them.
--
-- WHY THE ADDRESS ARBITER AND NOT AN EVENT OBJECT. svcCreateEvent hands
-- back handles, and a leaked handle in this project means a service-level
-- TargetLocked that survives until the process genuinely restarts. The
-- arbiter signals on a plain address in memory we already own: there is
-- nothing to create, nothing to close, and nothing to leak. A thread that
-- dies mid-wait leaves no residue.
--
-- The barrier is a `dmb ish; ret` pair in the selected SDK, not a syscall.
-- Every supported image declares its RVA; nothing scans executable text.
local M = {}

-- One arbiter stub as this module declares it: the offset key that names it
-- in an image profile, and the ABI syscall number it wraps.
---@class launcher.sync.stub
---@field key string offset key in the image profile
---@field svc integer ABI syscall number

-- The same stub once an image has been asked where it lives.
---@class launcher.sync.resolved_stub : launcher.sync.stub
---@field offset integer from sdk_base

-- What bind() hands back: the three primitives and the profiled barrier RVA.
---@class launcher.sync.primitives
---@field barrier_offset integer offset from sdk_base of the dmb ish; ret gadget
---@field barrier fun():nil
---@field wake fun(address: integer, count: integer?): number? result
---@field wait fun(address: integer, value: integer, timeout_ns: integer?): number? result

-- svcWaitForAddress / svcSignalToAddress stubs: `svc #n; ret`. Their
-- addresses come from the selected profile; syscall numbers below are ABI,
-- not image data. An image whose profile does not name these stubs has no
-- cross-thread primitives, and bind() says so instead of guessing.
---@type table<string, launcher.sync.stub>
M.STUBS = {
    wait = {key = "svc_wait", svc = 0x34},
    signal = {key = "svc_signal", svc = 0x35},
}

-- Resolve the stub addresses for one image, or nil + why.
---@param info table resolved image
---@return table<string, launcher.sync.resolved_stub>? stubs keyed by role
---@return string? reason
function M.stubs_for(info)
    ---@type table<string, launcher.sync.resolved_stub>
    local out = {}
    for name, stub in pairs(M.STUBS) do
        local rva = info and info.off and info.off[stub.key]
        if not rva then
            return nil, ("this image declares no %s stub"):format(stub.key)
        end
        out[name] = {offset = rva, key = stub.key, svc = stub.svc}
    end
    return out
end

-- Arbitration types for svcWaitForAddress.
M.WAIT_IF_LESS_THAN = 0
M.DECREMENT_AND_WAIT_IF_LESS_THAN = 1
M.WAIT_IF_EQUAL = 2

-- Signal types for svcSignalToAddress.
M.SIGNAL = 0
M.SIGNAL_AND_INCREMENT_IF_EQUAL = 1
M.SIGNAL_AND_MODIFY_BY_WAITING_COUNT_IF_EQUAL = 2

-- Bind the primitives.
--
-- call  : a launcher.native api (declare)
-- ffi   : the VM's ffi module
-- info  : {sdk_base=...}
-- Returns {barrier=fn, wake=fn, wait=fn, barrier_offset=n} or nil, why.
---@param ffi table
---@param call table a launcher.native api: {declare = fun(ret, args, address)}
---@param info table resolved image, with sdk_base and off
---@return launcher.sync.primitives? bound
---@return string? reason
function M.bind(ffi, call, info)
    assert(ffi and call and info and info.sdk_base, "sync.bind needs ffi, call and info")
    local base = info.sdk_base

    -- All three offsets must belong to this already-selected SDK profile.
    local stubs, stub_why = M.stubs_for(info)
    if not stubs then return nil, stub_why end

    local offset = info.off.barrier
    if type(offset) ~= "number" then
        return nil, "this image declares no barrier offset"
    end

    local barrier_fn = call.declare("void", {}, base + offset)
    -- Result svcWaitForAddress(void *address, u32 type, s64 value, s64 ns)
    local wait_fn = call.declare("uint32_t",
        {"void *", "uint32_t", "int64_t", "int64_t"},
        base + stubs.wait.offset)
    -- Result svcSignalToAddress(void *address, u32 type, s32 value, s32 count)
    local signal_fn = call.declare("uint32_t",
        {"void *", "uint32_t", "int32_t", "int32_t"},
        base + stubs.signal.offset)

    ---@param address integer
    ---@return ffi.cdata* pointer
    local function as_ptr(address)
        return ffi.cast("void *", ffi.cast("uintptr_t", address))
    end

    -- Becomes the primitive set as each call is attached below; the empty
    -- table is not one yet.
    local self = {barrier_offset = offset}

    ---@return nil
    function self.barrier() barrier_fn() end

    -- Wake up to `count` waiters. Count -1 means all of them; the kernel
    -- treats "nobody is waiting" as success, so the fast path costs one
    -- syscall and nothing else.
    ---@param address integer the word waiters are blocked on
    ---@param count integer? waiters to wake; -1, the default, means all
    ---@return number? result raw arbiter Result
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
    ---@param address integer the word to block on
    ---@param value integer the value it must still hold
    ---@param timeout_ns integer? nanoseconds; 0, the default, does not block
    ---@return number? result raw arbiter Result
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

---@param rc number? a Result as wait() returned it
---@return boolean
function M.normal_wait_result(rc)
    return rc == M.RESULT_OK or rc == M.RESULT_TIMEDOUT
        or rc == M.RESULT_INVALID_STATE
end

return M
