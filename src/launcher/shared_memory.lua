-- Shared memory between the launcher's threads.
--
-- love.thread threads are threads of ONE process: they already share an
-- address space. So there is no shared-memory object to create, no mapping
-- to establish and - this is the part that matters here - no handle to
-- leak. A leaked handle in this project means a service-level TargetLocked
-- that survives until the process genuinely restarts, so a mechanism with
-- nothing to close is worth preferring on its own.
--
-- What is actually needed is only:
--   1. a buffer that the allocating VM's collector will not take away, and
--   2. a way to hand its address to another Lua state.
--
-- (1) is the real hazard. ffi.new memory is owned by the collector of the
-- VM that allocated it; nothing in the consumer VM keeps it alive, and a
-- collection there would leave the other thread reading freed memory. The
-- anchor table below holds every region for the life of the process, which
-- is the only lifetime that is honest to promise across threads.
--
-- (2) is a one-time channel push at spawn, not a per-message cost: the
-- address crosses once, the data never crosses at all.
local M = {}

-- Regions are anchored for the life of the process. This module is loaded
-- once per VM and never unloaded, so entries here outlive every consumer.
local anchored = {}

M.ALIGN = 64 -- a cache line: producer and consumer indices must not share one

-- Allocate a region in this VM and anchor it.
--
-- Returns a handle {address=<number>, size=<bytes>, ptr=<uint8_t*>}. The
-- address is a plain Lua number so it survives a channel push unchanged.
function M.create(ffi, size, label)
    assert(ffi and ffi.new, "shared_memory.create needs the ffi module")
    assert(type(size) == "number" and size > 0 and size % 1 == 0,
           "shared_memory size must be a positive integer")
    -- Over-allocate so the usable base can be aligned: an unaligned index
    -- word shared between threads is a correctness problem, not a tuning
    -- detail.
    local backing = ffi.new("uint8_t[?]", size + M.ALIGN)
    local raw = tonumber(ffi.cast("uintptr_t", backing))
    local base = raw + ((M.ALIGN - (raw % M.ALIGN)) % M.ALIGN)
    local region = {address = base, size = size, label = label or "shared_memory",
                    backing = backing,
                    ptr = ffi.cast("uint8_t *", ffi.cast("uintptr_t", base))}
    anchored[#anchored + 1] = region
    return region
end

-- Attach to a region allocated by another thread.
--
-- Same address space, so this is a cast, not a mapping. The consumer must
-- never be the owner: it has no claim on the lifetime, which is why
-- create() anchors for the whole process rather than for a scope.
function M.attach(ffi, address, size)
    assert(ffi and ffi.cast, "shared_memory.attach needs the ffi module")
    assert(type(address) == "number" and address > 0, "shared_memory address must be a number")
    assert(type(size) == "number" and size > 0, "shared_memory size must be a number")
    assert(address % M.ALIGN == 0, "shared_memory address is not aligned")
    return {address = address, size = size, attached = true,
            ptr = ffi.cast("uint8_t *", ffi.cast("uintptr_t", address))}
end

-- How many regions this VM owns. Used by tests and by the status report;
-- a growing count across reconnects would mean regions are being leaked.
function M.owned() return #anchored end

return M
