-- Page-aligned, anchored scratch memory.
--
-- ffi reads, writes and casts work on these images; only CALLING a cdata
-- function pointer is fatal (see launcher.native_call). So buffers the
-- kernel will read - a frame, a thread stack, an out-handle slot - are
-- allocated here and kept alive until the owner drops them: a buffer the GC
-- frees while a thread is still running on it is a use-after-free the kernel
-- is holding.
local ffi = require("ffi")

local M = {}

M.PAGE = 0x1000

---@param address integer
---@return any pointer uint8_t* at that address
local function u8(address) return ffi.cast("uint8_t *", ffi.cast("uintptr_t", address)) end
---@param address integer
---@return any pointer uint32_t* at that address
local function u32(address) return ffi.cast("uint32_t *", ffi.cast("uintptr_t", address)) end

-- One allocator instance with its own anchor list, so a caller can release
-- everything it took without touching another caller's memory.
---@return table allocator
function M.new()
    local self = {held = {}}

    ---@class launcher.mem.block
    ---@field address integer page-aligned address the kernel sees
    ---@field bytes integer usable bytes from address
    ---@field backing any the cdata that owns the storage

    ---@param bytes integer
    ---@return launcher.mem.block block
    function self.alloc(bytes)
        assert(type(bytes) == "number" and bytes > 0 and bytes % 1 == 0,
               "allocation size must be a positive integer")
        local backing = ffi.new("uint8_t[?]", bytes + 2 * M.PAGE)
        local raw = tonumber(ffi.cast("uintptr_t", backing))
        assert(raw, "allocation has no readable address")
        local address = raw + (M.PAGE - raw % M.PAGE) % M.PAGE
        local block = {address = address, bytes = bytes, backing = backing}
        self.held[#self.held + 1] = block
        return block
    end

    ---@param bytes integer
    ---@return launcher.mem.block block
    function self.zeroed(bytes)
        local block = self.alloc(bytes)
        ffi.fill(u8(block.address), bytes, 0)
        return block
    end

    ---@param address integer
    ---@param bytes integer
    ---@param value integer?
    ---@return nil
    function self.fill(address, bytes, value) ffi.fill(u8(address), bytes, value or 0) end

    ---@param address integer
    ---@param data string
    ---@return nil
    function self.write(address, data) ffi.copy(u8(address), data, #data) end

    ---@param address integer
    ---@param count integer
    ---@return string
    function self.read(address, count) return ffi.string(u8(address), count) end

    ---@param address integer
    ---@return integer
    function self.r32(address) return tonumber(u32(address)[0]) or 0 end

    -- 64-bit reads return a Lua number (53 bits exact), enough for the
    -- 39-bit addresses and the counters this reads.
    ---@param address integer
    ---@return integer
    function self.r64(address)
        local lo = tonumber(u32(address)[0]) or 0
        local hi = tonumber(u32(address + 4)[0]) or 0
        return lo + hi * 0x100000000
    end

    ---@param address integer
    ---@param value integer
    ---@return nil
    function self.w32(address, value) u32(address)[0] = value % 0x100000000 end

    ---@param address integer
    ---@param value integer
    ---@return nil
    function self.w64(address, value)
        self.w32(address, value % 0x100000000)
        self.w32(address + 4, math.floor(value / 0x100000000))
    end

    -- Drop every reference and collect. ONLY safe once nothing outside this
    -- process still holds an address - every thread joined, every handle
    -- closed - so the caller releases after teardown, never mid-run.
    ---@return nil
    function self.release()
        self.held = {}
        collectgarbage("collect")
        collectgarbage("collect")
    end

    return self
end

return M
