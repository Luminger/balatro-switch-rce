-- The console's wall clock, read from the SDK rather than from libc.
--
-- libc's time() is not the same clock on every title. Its CLOCK_REALTIME is
-- a function pointer inside the SDK that defaults to "ticks since boot";
-- one supported SDK repoints it at the real clock during its own startup
-- and the others never do, so os.time() answers 1970 plus uptime there.
-- nn::time itself is initialised by every supported title and answers the
-- same everywhere, so this asks it directly.
--
-- This is the only place the launcher reads a wall clock. launcher.log
-- turns one reading into the wall time of every line (see its TIME notes).
local offsets = require("launcher.offsets")
local M = {}

-- Bind a reader for this image. The reader costs one native call.
---@param ffi table the LuaJIT ffi module
---@param info table? resolved image
---@param declare fun(ret: string, args: string[], address: integer): function native declare
---@return (fun(): number?, string?)? now reads POSIX seconds UTC, or nil and a reason
---@return string? reason why no reader could be bound
function M.bind(ffi, info, declare)
    local declared, why = offsets.require(info, {"time_initialized", "time_now"})
    if not declared then return nil, why end
    ---@cast info table
    if type(declare) ~= "function" then return nil, "native FFI unavailable" end
    local initialized = declare("int", {}, info.sdk_base + info.off.time_initialized)
    local current = declare("uint32_t", {"void *"}, info.sdk_base + info.off.time_now)
    return function()
        -- GetCurrentTime assumes an initialised library; asking first keeps
        -- a title that has not done so from being a crash instead of a reason.
        -- The answer is a C bool: only the low byte is defined.
        if tonumber(initialized()) % 256 == 0 then
            return nil, "the title has not initialised nn::time"
        end
        -- A fresh zeroed PosixTime per read: this LuaJIT build mishandles
        -- some 64-bit cdata stores (docs/luajit-build-defects.md), so
        -- nothing is written to it from Lua.
        local out = ffi.new("int64_t[1]")
        local result = tonumber(current(out))
        if result ~= 0 then
            return nil, ("GetCurrentTime failed: 0x%x"):format(result or -1)
        end
        local seconds = tonumber(out[0])
        if not (seconds and seconds > 0) then
            return nil, "the system clock reported no time"
        end
        return seconds
    end
end

return M
