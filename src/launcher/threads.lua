-- Owning native threads.
--
-- A frame is only useful if something runs it, and what runs it is a
-- thread whose entry point is longjmp. Every such thread is a kernel
-- object this process must account for, so this module is a LEDGER first
-- and a convenience second: it refuses operations that would lose track of
-- a thread, and it can say at any moment what it still owns and whether
-- anything it started was never joined.
--
-- THREE FACTS ABOUT THIS IMAGE shape the whole thing:
--
--   * create stores a TAGGED pointer, block | 7. An assertion that a
--     thread pointer is 8-aligned is wrong here and would reject every
--     thread started.
--   * join takes the tagged value as-is and validates the tag itself.
--     try_wait wants the ThreadType, which sits at offset 0 of the block,
--     so it takes the value MASKED.
--   * after join the block is destroyed and freed, so the pointer is
--     dead. It must never serve as an identity afterwards, because a
--     later thread can be handed the same address.
--
-- Nothing here touches ffi or the console: the native calls and the
-- scratch memory arrive as injected functions, so the ledger's rules are
-- checkable offline, which is where rules like these are worth checking.
local offsets = require("launcher.offsets")

local M = {}

-- The low bits create sets on the pointer it stores.
M.TAG = 7

-- The SDK entry points a thread ledger drives. frames owns the gadgets a
-- frame is built from; these are the ones that start, wait for and end the
-- thread that runs it.
M.GADGET_KEYS = {"thread_create", "thread_join", "thread_exit",
                 "thread_try_wait", "thread_sleep"}

-- Resolve them for an image, verifying each against the profile's declared
-- bytes first.
--
-- An image that does not declare them has no threads, rather than threads
-- entered at another image's addresses - which at native speed is not a
-- failure, it is a wild jump into whatever happens to be there.
---@param ffi table
---@param info table resolved image
---@return table? gadgets absolute addresses by key
---@return string? reason
function M.gadgets(ffi, info)
    if not (info and info.sdk_base and info.off) then
        return nil, "unresolved image"
    end
    local out = {}
    for _, key in ipairs(M.GADGET_KEYS) do
        local ok, why = offsets.verify(ffi, info, key)
        if not ok then return nil, why end
        out[key] = info.sdk_base + info.off[key]
    end
    return out
end

-- The pseudo-handle meaning "the thread asking". A thread pins itself with
-- this, because what create returns is a ThreadType pointer and the core
-- mask SVC wants a kernel handle.
M.SELF = 0xffff8000

---@class launcher.threads.thread
---@field id integer slot index
---@field tagged integer? pointer as create stored it; nil once joined
---@field masked integer? pointer without the tag; nil once joined
---@field slot integer address of the 16-byte slot
---@field frame integer address of the frame's jump buffer
---@field label string
---@field joined boolean
---@field core integer? set once the thread has been pinned

-- ops.create(slot, attr, entry, arg) -> Result
-- ops.read_slot(slot)                -> the pointer create stored
-- ops.join(tagged, retval)           -> Result
-- ops.try_wait(masked, a, b)         -> 1 when finished        (optional)
-- ops.set_core(masked, ideal, mask)  -> Result                 (optional)
-- ops.slot(id)                       -> address of a 16-byte scratch slot
--
-- `slots` is how many 16-byte slots the caller actually allocated. It is
-- not advisory: ids are handed out in sequence, so a ledger that outlives
-- its caller's buffer writes past the end of it. Ids are reused once a
-- thread is joined, so a wave of N concurrent threads needs N slots, not N
-- times the number of waves.
---@param ops table
---@param slots integer
---@return table ledger
function M.new(ops, slots)
    assert(type(ops) == "table", "threads.new needs an ops table")
    for _, name in ipairs({"create", "join", "slot", "read_slot"}) do
        assert(type(ops[name]) == "function", "threads.new needs ops." .. name)
    end
    assert(type(slots) == "number" and slots >= 1 and slots % 1 == 0,
           "threads.new needs the number of slots the caller allocated")

    local self = {live = {}, started = 0, joined = 0, failed = 0, lost = 0,
                  slots = slots, free = {}}
    for i = slots, 1, -1 do self.free[#self.free + 1] = i end

    ---@return integer
    function self:count() return self.started - self.joined end

    -- Start a frame as a thread. `frame` is where its jump buffer lives
    -- and `entry` is longjmp.
    ---@param frame integer
    ---@param entry integer
    ---@param label string?
    ---@return launcher.threads.thread? thread
    ---@return string? reason
    function self:start(frame, entry, label)
        local id = table.remove(self.free)
        if not id then
            return nil, ("no free thread slot: all %d are in use"):format(self.slots)
        end
        local slot = ops.slot(id)
        local rc = ops.create(slot, 0, entry, frame)
        if rc ~= 0 then
            self.failed = self.failed + 1
            self.free[#self.free + 1] = id
            return nil, ("create failed: 0x%x"):format(rc)
        end
        local tagged = ops.read_slot(slot)
        -- A pointer without the tag means the contract changed under us.
        -- Carrying on would hand join something it will refuse and
        -- try_wait something misaligned, so stop here instead.
        if tagged % 8 ~= M.TAG then
            self.failed = self.failed + 1
            self.free[#self.free + 1] = id
            return nil, ("thread pointer 0x%x lacks the expected tag %d")
                :format(tagged, M.TAG)
        end
        self.started = self.started + 1
        local thread = {id = id, tagged = tagged, masked = tagged - M.TAG,
                        slot = slot, frame = frame, joined = false,
                        label = label or ("thread" .. id)}
        self.live[id] = thread
        return thread
    end

    -- Pin a thread to a core. try_wait and the core mask both want the
    -- MASKED pointer, since the ThreadType is at offset 0 of the block.
    ---@param thread launcher.threads.thread
    ---@param core integer 0..5
    ---@return boolean? ok
    ---@return string? reason
    function self:pin(thread, core)
        assert(ops.set_core, "this ops table cannot pin")
        assert(self.live[thread.id], "cannot pin a thread that is not owned")
        assert(core >= 0 and core <= 5, "core must be 0..5 (process mask 0x3f)")
        local rc = ops.set_core(thread.masked, core, 2 ^ core)
        if rc ~= 0 then return nil, ("set core failed: 0x%x"):format(rc) end
        thread.core = core
        return true
    end

    ---@param thread launcher.threads.thread
    ---@return boolean
    function self:finished(thread)
        assert(ops.try_wait, "this ops table cannot poll")
        assert(self.live[thread.id], "cannot poll a thread that is not owned")
        return ops.try_wait(thread.masked, 0, 0) == 1
    end

    -- Join, which destroys the block. Afterwards the pointer is dead and
    -- the ledger forgets it, so a stale reference cannot address a thread
    -- that no longer exists.
    ---@param thread launcher.threads.thread
    ---@return boolean? ok
    ---@return string? reason
    function self:join(thread)
        assert(self.live[thread.id], "cannot join a thread that is not owned")
        local rc = ops.join(thread.tagged, 0)
        if rc ~= 0 then return nil, ("join failed: 0x%x"):format(rc) end
        self.live[thread.id] = nil
        self.free[#self.free + 1] = thread.id
        self.joined = self.joined + 1
        thread.joined = true
        thread.tagged, thread.masked = nil, nil
        return true
    end

    -- Join everything, reporting every failure rather than stopping at the
    -- first: a wave that half finished still has to be cleaned up.
    ---@return boolean? ok
    ---@return string? reason
    function self:join_all()
        local problems = {}
        for id, thread in pairs(self.live) do
            local ok, why = self:join(thread)
            if not ok then
                problems[#problems + 1] = thread.label .. ": " .. tostring(why)
                -- Stop tracking it, so a later sweep does not retry a
                -- thread the kernel has already lost, but COUNT it as
                -- lost: the ledger must not look balanced when something
                -- it started was never accounted for.
                self.live[id] = nil
                -- A lost thread's slot is NOT returned to the pool. The
                -- kernel may still own that block, and handing the slot to
                -- a new thread would let create overwrite it.
                self.lost = self.lost + 1
            end
        end
        if #problems > 0 then return nil, table.concat(problems, "; ") end
        return true
    end

    -- Balanced means every thread this ledger started was joined. A lost
    -- thread keeps it unbalanced for the life of the ledger: that is the
    -- durable signal, and it is deliberately not clearable.
    ---@return boolean balanced
    ---@return integer outstanding
    function self:balanced()
        local outstanding = 0
        for _ in pairs(self.live) do outstanding = outstanding + 1 end
        return outstanding == 0 and self.started == self.joined
               and self.lost == 0, outstanding
    end

    ---@return table
    function self:report()
        local balanced, outstanding = self:balanced()
        return {started = self.started, joined = self.joined,
                failed = self.failed, lost = self.lost,
                outstanding = outstanding, balanced = balanced,
                slots = self.slots, free = #self.free}
    end

    return self
end

return M
