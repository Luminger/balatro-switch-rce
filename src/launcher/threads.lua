-- Owning raw kernel threads that run a frame and exit.
--
-- WHY RAW. nn::os::CreateThread hangs inside its own bookkeeping when it is
-- driven this way. svcCreateThread does not: the kernel takes an entry
-- point, an argument, a stack top, a priority and a core, which is exactly
-- what a frame needs. The entry point is the SDK's longjmp gadget and the
-- argument is a frame's jump buffer (see launcher.frames); the frame itself
-- runs with no interpreter in the loop, which is what buys tight timing and
-- a dispatch order that is a property of the plan rather than of luck.
--
-- WHY ONE CORE. Horizon runs the highest-priority runnable thread on a
-- core, so pinning every thread to one core at contiguous priorities makes
-- the dispatch order deterministic. The priority and core are borrowed from
-- the thread we are already on, which the kernel answers for on every image
-- rather than through an image-specific thread-manager walk.
--
-- This module is a LEDGER and pure lifecycle logic: native calls, the clock
-- and scratch memory all arrive injected, so the rules are checkable
-- offline. Only the thread spawn itself is hardware-only.
local offsets = require("launcher.offsets")

local M = {}

-- The handle value the kernel reads as "this thread".
M.CURRENT_THREAD = 0xffff8000
-- One thread's stack. A frame's longjmp immediately pivots SP into the
-- frame's own stack region, so this is barely touched, but svcCreateThread
-- still needs a valid, page-aligned, writable mapping of this size.
M.STACK_BYTES = 0x10000
-- How long a join waits before reporting the thread as still running.
M.JOIN_TIMEOUT_NS = 2000000000

-- The raw svc veneers a native thread needs, plus the longjmp entry point.
M.GADGET_KEYS = {"svc_create_thread", "svc_start_thread", "svc_exit_thread",
                 "svc_get_priority", "svc_get_core_mask", "svc_set_core_mask",
                 "svc_wait_sync", "svc_close_handle", "frame_longjmp"}

-- Resolve the gadget addresses from the centrally identified image profile.
-- An image without these declared offsets has no native-thread feature.
---@param ffi table
---@param info table resolved image
---@return table? gadgets absolute addresses by key
---@return string? reason
function M.gadgets(ffi, info)
    local ok, why = offsets.require(info, M.GADGET_KEYS)
    if not ok then return nil, why end
    local out = {}
    for _, key in ipairs(M.GADGET_KEYS) do
        out[key] = info.sdk_base + info.off[key]
    end
    return out
end

-- Declare the native calls over the launcher's call surface.
--
-- The out-handle and out-index arguments are POINTERS the veneer writes
-- through; the kernel's own result is the function's return value.
---@param call table a launcher.native api: {declare = fun(ret, args, address): function}
---@param gadgets table absolute gadget addresses, as M.gadgets returned
---@return table native the bound calls
function M.bind(call, gadgets)
    assert(type(call) == "table" and type(call.declare) == "function",
           "threads.bind needs a native-call surface")
    local word, pointer, long = "uint32_t", "void *", "uint64_t"
    ---@param ret string
    ---@param args string[]
    ---@param key string
    ---@return function
    local function fn(ret, args, key)
        local declared = call.declare(ret, args, gadgets[key])
        ---@param ... any
        ---@return integer
        return function(...) return tonumber(declared(...)) or -1 end
    end
    return {
        create = fn(word, {pointer, pointer, long, long, word, word}, "svc_create_thread"),
        start = fn(word, {word}, "svc_start_thread"),
        set_core_mask = fn(word, {word, word, long}, "svc_set_core_mask"),
        wait_sync = fn(word, {pointer, pointer, word, long}, "svc_wait_sync"),
        close = fn(word, {word}, "svc_close_handle"),
        get_priority = fn(word, {pointer, word}, "svc_get_priority"),
        get_core_mask = fn(word, {pointer, pointer, word}, "svc_get_core_mask"),
    }
end

-- Borrow this thread's priority and core, which every spawned thread is
-- derived from. An ideal core of -1 ("no preference") resolves to the
-- lowest core the affinity mask actually permits, since a thread pinned
-- outside the mask is refused by the kernel.
---@param native table the bound calls
---@param mem table scratch memory api: {zeroed, r32, r64}
---@return table? scheduling {priority, core, mask}
---@return string? reason
function M.scheduling(native, mem)
    local out = mem.zeroed(0x40)
    local rc = native.get_priority(out.address, M.CURRENT_THREAD)
    if rc ~= 0 then return nil, ("GetThreadPriority = 0x%x"):format(rc) end
    local priority = mem.r32(out.address)
    rc = native.get_core_mask(out.address + 0x10, out.address + 0x18, M.CURRENT_THREAD)
    if rc ~= 0 then return nil, ("GetThreadCoreMask = 0x%x"):format(rc) end
    local ideal = mem.r32(out.address + 0x10)
    local mask = mem.r64(out.address + 0x18)
    local core = ideal
    if core == 0xffffffff or core > 7 then
        core = nil
        for bit = 0, 7 do
            if math.floor(mask / 2 ^ bit) % 2 == 1 then core = bit; break end
        end
    end
    if core == nil then return nil, ("core mask 0x%x permits no core"):format(mask) end
    if priority < 1 or priority > 58 then
        return nil, ("priority %d leaves no room for workers"):format(priority)
    end
    return {priority = priority, core = core, mask = mask}
end

---@class launcher.threads.thread
---@field handle integer kernel handle, 0 once joined or discarded
---@field label string
---@field priority integer
---@field stack any anchored stack allocation
---@field handle_buf integer out-handle slot
---@field wait_buf integer out-index slot and handle array
---@field started boolean
---@field joined boolean

-- A ledger over a bound native, scratch memory and resolved gadgets.
--
-- `mem` is the scratch api: zeroed(bytes)->{address,backing}, fill, r32,
-- w32, w64. Allocations are ANCHORED by the ledger for the life of each
-- thread: a stack the GC frees while its thread is still running is a
-- use-after-free the kernel is holding.
---@param native table the bound calls, as M.bind returned
---@param mem table scratch memory api
---@param gadgets table absolute gadget addresses
---@param scheduling table borrowed {priority, core, mask}
---@return table ledger
function M.new(native, mem, gadgets, scheduling)
    assert(type(native) == "table" and type(mem) == "table"
           and type(gadgets) == "table" and type(scheduling) == "table",
           "threads.new needs native, mem, gadgets and scheduling")
    local self = {live = {}, started = 0, joined = 0, failed = 0,
                  next_priority = scheduling.priority}

    ---@return integer
    function self:count()
        local n = 0
        for _ in pairs(self.live) do n = n + 1 end
        return n
    end

    -- Create a thread that will run the frame at `frame_base`, pin it to the
    -- wave's core, and start it. Each thread gets the next priority up, so a
    -- wave's dispatch order on one core is the order they were spawned.
    ---@param frame_base integer the frame's jump buffer address (non-relocatable)
    ---@param label string?
    ---@return launcher.threads.thread? thread
    ---@return string? reason
    function self:spawn(frame_base, label)
        local stack = mem.zeroed(M.STACK_BYTES)
        local slots = mem.zeroed(0x100)
        local handle_buf, wait_buf = slots.address, slots.address + 0x40
        local priority = self.next_priority
        local rc = native.create(handle_buf, gadgets.frame_longjmp, frame_base,
                                 stack.address + M.STACK_BYTES, priority, scheduling.core)
        if rc ~= 0 then
            self.failed = self.failed + 1
            return nil, ("svcCreateThread = 0x%x"):format(rc)
        end
        local handle = mem.r32(handle_buf)
        if handle == 0 then
            self.failed = self.failed + 1
            return nil, "svcCreateThread returned a zero handle"
        end
        ---@type launcher.threads.thread
        local thread = {handle = handle, label = label or ("thread" .. (self.started + 1)),
                        priority = priority, stack = stack, handle_buf = handle_buf,
                        wait_buf = wait_buf, started = false, joined = false}
        rc = native.set_core_mask(handle, scheduling.core, 2 ^ scheduling.core)
        if rc ~= 0 then
            native.close(handle)
            self.failed = self.failed + 1
            return nil, ("svcSetThreadCoreMask = 0x%x"):format(rc)
        end
        rc = native.start(handle)
        if rc ~= 0 then
            native.close(handle)
            self.failed = self.failed + 1
            return nil, ("svcStartThread = 0x%x"):format(rc)
        end
        thread.started = true
        self.started = self.started + 1
        self.next_priority = math.min(priority + 1, 58)
        self.live[handle] = thread
        return thread
    end

    -- Wait for a thread to exit, then close its handle. A join that times
    -- out leaves the thread owned and reports false: the caller must not
    -- free the frame or stack of a thread the kernel may still be running.
    ---@param thread launcher.threads.thread
    ---@param timeout_ns integer?
    ---@return boolean ok
    ---@return string? reason
    function self:join(thread, timeout_ns)
        assert(self.live[thread.handle], "cannot join a thread that is not owned")
        mem.w64(thread.wait_buf, 0)
        mem.w32(thread.wait_buf + 8, thread.handle)
        local rc = native.wait_sync(thread.wait_buf, thread.wait_buf + 8, 1,
                                   timeout_ns or M.JOIN_TIMEOUT_NS)
        if rc ~= 0 then
            return false, ("svcWaitSynchronization = 0x%x"):format(rc)
        end
        native.close(thread.handle)
        self.live[thread.handle] = nil
        thread.joined = true
        thread.handle = 0
        self.joined = self.joined + 1
        return true
    end

    -- Join every live thread, reporting each failure rather than stopping at
    -- the first. A thread that does not exit keeps its handle owned, so its
    -- frame and stack stay anchored.
    ---@param timeout_ns integer?
    ---@return boolean? ok
    ---@return string? reason
    function self:join_all(timeout_ns)
        local problems = {}
        for _, thread in pairs(self.live) do
            local ok, why = self:join(thread, timeout_ns)
            if not ok then problems[#problems + 1] = thread.label .. ": " .. tostring(why) end
        end
        if #problems > 0 then return nil, table.concat(problems, "; ") end
        return true
    end

    ---@return table report {started, joined, failed, outstanding, balanced}
    function self:report()
        local outstanding = self:count()
        return {started = self.started, joined = self.joined, failed = self.failed,
                outstanding = outstanding,
                balanced = outstanding == 0 and self.started == self.joined}
    end

    return self
end

return M
