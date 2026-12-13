-- Derive the native module bases. No scanning, no hardcoded base, no dlsym.
--
--   main_base = funcinfo(love.graphics.present).addr - offsets.present
--   sdk_base  = *(main_base + offsets.got_memcpy) - offsets.sdk.memcpy
--
-- Both are then CONFIRMED by reading the MOD0 magic, so a wrong table entry
-- cannot send us walking into unmapped memory. This replaced a backward page
-- scan for the MOD0 header, which is unsound by construction - it must
-- eventually read off the end of the mapping, and it duly segfaulted the
-- host harness before it ever reached hardware.
--
-- ffi.C is useless here: it resolved 0/12 symbols on hardware, i.e. there is
-- no dlsym, which is exactly why the GOT trick is needed.

local log = require("launcher.log")
local bytes = require("launcher.bytes")
local offsets = require("launcher.offsets")

local M = {}

local MOD0_MAGIC = 0x30444f4d   -- "MOD0"

---@param ffi table
---@param a integer address to read
---@return integer word
local function rd32(ffi, a) return ffi.cast("uint32_t*", ffi.cast("uintptr_t", a))[0] end

-- A 64-bit read stays cdata: a word out of the image is not promised to
-- convert, which is why every caller below either tonumbers it with a check
-- or only formats it.
---@param ffi table
---@param a integer address to read
---@return any word uint64_t cdata
local function rd64(ffi, a) return ffi.cast("uint64_t*", ffi.cast("uintptr_t", a))[0] end

---@param v any number or integer cdata
---@return string
local function hex(v) return string.format("0x%x", tonumber(v) or 0) end


-- The game is never loaded; read the title's unshadowed romfs version.
---@return string? version first line of version.jkr, if the title ships one
function M.version()
    local v = love.filesystem.read("version.jkr")
    return type(v) == "string" and v:match("^[^\r\n]+") or nil
end

-- A version string is only a hint; see offsets.lua. Kept for the log banner
-- and for tests that need a specific profile by name.
---@param version string?
---@return table? profile one of offsets.profiles
function M.table_for(version)
    return offsets.for_version(version)
end

-- Identify the main image once from the running `present` code. Declared
-- order makes selection reproducible. The Japanese and Western GC bases
-- share the first 16 bytes at DIFFERENT RVAs; their distinguishing tail
-- keeps the profiles separate. The SDK is identified below from the
-- selected main's memcpy GOT target and its own fixed code anchor.
---@param ffi table
---@param anchor integer address of the running `present`, from jit.util.funcinfo
---@return table? profile one of offsets.profiles
---@return string? reason
local function select_profile(ffi, anchor)
    local widest = 0
    for _, profile in ipairs(offsets.profiles) do
        local signature = profile.expect and profile.expect.present_head
        if type(signature) ~= "string" or #signature < 32
            or #signature % 2 ~= 0 then
            return nil, ("profile %s declares no full main identity anchor")
                :format(tostring(profile.id))
        end
        local tail = profile.expect.present_tail
        if tail ~= nil and (type(tail) ~= "string" or #tail == 0
            or #tail % 2 ~= 0 or type(profile.expect.present_tail_offset) ~= "number") then
            return nil, ("profile %s declares an invalid present tail")
                :format(tostring(profile.id))
        end
        if #signature > widest then widest = #signature end
    end
    if widest == 0 then return nil, "no known native image profile" end

    -- One read of the widest signature, then prefix comparisons.
    local actual = bytes.read_hex(ffi, anchor, widest / 2)
    local tried = {}
    for _, profile in ipairs(offsets.profiles) do
        local signature = profile.expect.present_head
        if actual:sub(1, #signature) == signature then
            local expect = profile.expect
            local tail = expect.present_tail
            if tail == nil or
                bytes.read_hex(ffi, anchor + expect.present_tail_offset, #tail / 2) == tail then
                return profile
            end
        end
        tried[#tried + 1] = profile.id
    end
    return nil, ("unsupported present code image %s (tried: %s)")
        :format(actual:sub(1, 16), table.concat(tried, ", "))
end

-- The executable signature selects the game. A LÖVE save-root label is a
-- filesystem convention, not independent evidence about the code image.
-- It must never override or second-guess the verified native profile.

-- One successful detection line: game, independently read version when
-- available, and the save build. Module bases remain in the returned image
-- for diagnostics; repeating them on every boot adds no useful headline.
---@param profile table the verified code profile
---@param version string? unshadowed title metadata
---@param build string the launcher's savedata build identity
---@return string line
function M.detection(profile, version, build)
    local key = tostring(profile.game or "unknown")
    local game = key:gsub("%-", " "):gsub("%f[%a]%l", string.upper)
    local found = version or (type(profile.id) == "string" and
        profile.id:sub(#key + 2)) or tostring(profile.id)
    if found == "" then found = tostring(profile.id) end
    return ("%s %s / launcher %s"):format(game, found, build)
end

-- What a successful resolve hands to every native module: the one selected
-- image profile, its two module bases, and its SDK offset table. No native
-- module re-identifies an individual gadget at its address.
---@class launcher.resolve.image
---@field profile string      profile id, e.g. "balatro-1.0.1o"
---@field game string?        game key the profile names, e.g. "balatro"
---@field version string?     romfs version string; a hint, never a key
---@field identity string?    declared save-root directory, not a game detector
---@field app_id integer?      application id a save belongs to
---@field main_base integer   resolved base of the main module
---@field sdk_base integer    resolved base of the nnSdk module
---@field off table           the profile's sdk offsets, by key

---@param ffi table
---@return launcher.resolve.image? image
---@return string? reason
function M.resolve(ffi)
    local version = M.version()

    local ok_util, util = pcall(require, "jit.util")
    if not ok_util then return nil, "jit.util unavailable" end
    local info = util.funcinfo(love.graphics.present)
    if not (info and info.addr) then return nil, "no present anchor" end
    local anchor = tonumber(info.addr)
    -- The anchor is both the address the signature is read from and the
    -- value every module base is derived from, so it is checked before
    -- either use.
    if not anchor then return nil, "present anchor has no readable address" end

    local b, why = select_profile(ffi, anchor)
    if not b then return nil, why end
    if not b.present then
        return nil, ("profile %s names no present offset"):format(tostring(b.id))
    end

    log.phase("resolve:main")
    local main_base = anchor - b.present
    if main_base % 0x1000 ~= 0 then
        return nil, "present anchor does not yield a page-aligned main module"
    end
    if rd32(ffi, main_base + 4) ~= b.mod0 or rd32(ffi, main_base + b.mod0) ~= MOD0_MAGIC then
        return nil, ("main base %s failed the MOD0 check"):format(hex(main_base))
    end

    log.phase("resolve:sdk")
    local slot = rd64(ffi, main_base + b.got_memcpy)
    -- The GOT slot is the address we are about to READ: a word that will
    -- not convert to a number is not a pointer, and must not be followed.
    local slot_address = tonumber(slot)
    if not slot_address then
        return nil, "memcpy GOT slot does not hold a readable address"
    end
    local memcpy_head = b.expect and b.expect.memcpy_head
    if type(memcpy_head) ~= "string" or #memcpy_head < 32
        or #memcpy_head % 2 ~= 0 then
        return nil, "selected profile declares no full SDK identity anchor"
    end
    if bytes.read_hex(ffi, slot_address, #memcpy_head / 2) ~= memcpy_head then
        return nil, "memcpy GOT points to a different or interposed SDK image"
    end
    local sdk_base = slot_address - b.sdk.memcpy
    if sdk_base % 0x1000 ~= 0 then
        return nil, "memcpy GOT does not yield a page-aligned SDK module"
    end
    if rd32(ffi, sdk_base + 4) ~= b.sdk.mod0 or rd32(ffi, sdk_base + b.sdk.mod0) ~= MOD0_MAGIC then
        return nil, ("sdk base %s failed the MOD0 check (GOT slot %s)"):format(hex(sdk_base), hex(slot))
    end

    log.success("GAME", M.detection(b, version, log.build_id))
    return { profile = b.id, game = b.game, version = version,
             -- The application id a save belongs to. accounts.survey names
             -- each user's save by it, and its absence here is why that
             -- survey refused on every console while the test supplied the
             -- field itself.
             app_id = b.app_id,
             -- The save identity directory this title sets. A save opened
             -- from the outside is rooted above it (launcher.savedata).
             identity = b.identity,
             main_base = main_base, sdk_base = sdk_base,
             off = b.sdk }
end

return M
