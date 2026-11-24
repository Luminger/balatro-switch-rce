-- One-shot binary probe. Writes launcher_diag.txt with the raw byte signatures
-- needed to profile a new Balatro version for the native-call bridge.
-- This file is deleted after execution by app.lua; it never runs twice.
local ffi, log = ...

---@param addr number address to read from; the caller owns it being mapped
---@param n integer bytes to read
---@return string hex lowercase, two characters per byte
local function hex(addr, n)
    local p = ffi.cast("const uint8_t*", ffi.cast("uintptr_t", addr))
    local t = {}
    for i = 0, n-1 do t[i+1] = ("%02x"):format(tonumber(p[i])) end
    return table.concat(t)
end
---@param addr number address to read from
---@return number? word nil when the read did not yield a number
local function rd32(addr)
    return tonumber(ffi.cast("const uint32_t*", ffi.cast("uintptr_t", addr))[0])
end
---@param addr number address to read from
---@return number? word nil when the read did not yield a number
local function rd64(addr)
    return tonumber(ffi.cast("const uint64_t*", ffi.cast("uintptr_t", addr))[0])
end

local out = {}
---@param s string one diagnostic line, also echoed to the launcher log
---@return nil
local function w(s) out[#out+1] = s; log.log("[PROBE] " .. s) end

local ver = love.filesystem.read("version.jkr")
w("version_jkr = " .. tostring(ver or "nil"):gsub("\n", " | "))

local ok_util, util = pcall(require, "jit.util")
if not ok_util then w("FATAL: no jit.util"); goto done end
do
    local info = util.funcinfo(love.graphics.present)
    if not (info and info.addr) then w("FATAL: no present anchor"); goto done end
    local anchor = tonumber(info.addr)
    if not anchor then w("FATAL: present anchor has no readable address"); goto done end
    w(("present_anchor = 0x%x"):format(anchor))
    w("present_head_32 = " .. hex(anchor, 32))

    -- Sweep page-aligned bases. The present function can be anywhere from
    -- 0x10000 to 0x200000 into main depending on the build. Step by 4 to
    -- catch non-page-aligned anchors, but only test page-aligned bases.
    local main_base, present_off
    for off = 0x1000, 0x200000, 4 do
        local base = anchor - off
        if base % 0x1000 == 0 and base > 0 then
            local ok_rd, m0 = pcall(rd32, base + 4)
            if ok_rd and m0 and m0 > 0 and m0 < 0x800000 then
                local ok_m, magic = pcall(rd32, base + m0)
                if ok_m and magic == 0x30444f4d then -- MOD0
                    main_base, present_off = base, off
                    break
                end
            end
        end
    end
    if not main_base then w("FATAL: no main base found in sweep"); goto done end
    w(("MAIN_BASE = 0x%x"):format(main_base))
    w(("PRESENT_OFFSET = 0x%x"):format(present_off))
    w(("MOD0_OFFSET = 0x%x"):format(rd32(main_base + 4)))
    w("main_head_64 = " .. hex(main_base, 64))

    -- Find SDK via GOT scan: look for pointers into high address space
    -- Scan GOT for any pointer into the SDK address range. The GOT region
    -- and the SDK's memcpy offset can both shift between builds.
    local sdk_base, got_memcpy_off, sdk_memcpy_off
    for got = 0x200000, 0x400000, 8 do
        local ok_g, slot = pcall(rd64, main_base + got)
        if ok_g and slot and slot > 0x7000000000 and slot < 0x8000000000 then
            for moff = 0x40000, 0x200000, 0x10 do
                local sdk = slot - moff
                if sdk % 0x1000 == 0 and sdk > 0 then
                    local ok_s, sm = pcall(rd32, sdk + 4)
                    if ok_s and sm and sm > 0 and sm < 0x800000 then
                        local ok_m, magic = pcall(rd32, sdk + sm)
                        if ok_m and magic == 0x30444f4d then
                            sdk_base = sdk
                            got_memcpy_off = got
                            sdk_memcpy_off = moff
                            goto sdk_found
                        end
                    end
                end
            end
        end
    end
    ::sdk_found::
    if not sdk_base then w("WARN: SDK base not found via GOT scan"); goto done end
    w(("SDK_BASE = 0x%x"):format(sdk_base))
    w(("GOT_MEMCPY = 0x%x"):format(got_memcpy_off))
    w(("SDK_MEMCPY = 0x%x"):format(sdk_memcpy_off))
    w("sdk_head_64 = " .. hex(sdk_base, 64))

    -- Dump bytes at all known 1.0.1f gadget offsets to see if they moved
    local gadgets = {
        {"thunk_ptr",       0x8b1ac, 24},
        {"launder",         0x76410, 64},
        {"fiber_switch",    0x135cd4, 120},
        {"fiber_pop_gp",    0x3aba24, 32},
        {"fiber_capture",   0x32d3c, 24},
        {"ret_zero",        0x76450, 8},
        {"nifm_init",       0x4c8e0, 16},
        {"nifm_submit_now", 0x4c910, 16},
        {"nifm_ip",         0x4c870, 16},
        {"sock_init",       0x41370, 16},
        {"sock_error",      0x40c40, 16},
        {"socket",          0x3fbb0, 16},
        {"bind",            0x3f9d0, 16},
        {"listen",          0x3fa70, 16},
        {"accept",          0x3fb10, 16},
        {"fcntl",           0x3f890, 16},
        {"setsockopt",      0x3f930, 16},
        {"poll",            0x3fc50, 16},
        {"recv",            0x3fcf0, 16},
        {"send",            0x3fd90, 16},
        {"close",           0x3f7f0, 16},
        {"memcpy",          sdk_memcpy_off, 16},
    }
    for _, g in ipairs(gadgets) do
        w(("sdk_%s_0x%x = %s"):format(g[1], g[2], hex(sdk_base + g[2], g[3])))
    end

    -- Main module: BC_FUNCC and known offsets
    local main_locs = {
        {"present",         present_off, 32},
        {"bc_funcc_55628",  0x55628, 32},
    }
    for _, g in ipairs(main_locs) do
        w(("main_%s_0x%x = %s"):format(g[1], g[2], hex(main_base + g[2], g[3])))
    end

    -- Compute sha256-style fingerprint of main and SDK first 4KB
    ---@return string hex 8-digit FNV-1a over main's first 4 KB
    w("main_first_4k_fnv = " .. (function()
        local h = 2166136261
        for i = 0, 4095 do
            h = bit.bxor(h, tonumber(ffi.cast("uint8_t*", ffi.cast("uintptr_t", main_base))[i]))
            local lo = bit.band(h, 0xFFFF)
            local hi = bit.rshift(h, 16)
            h = bit.band(lo * 16777619 + bit.lshift(bit.band(hi * 16777619, 0xFFFF), 16), 0xFFFFFFFF)
        end
        return bit.tohex(h)
    end)())
    ---@return string hex 8-digit FNV-1a over the SDK's first 4 KB
    w("sdk_first_4k_fnv = " .. (function()
        local h = 2166136261
        for i = 0, 4095 do
            h = bit.bxor(h, tonumber(ffi.cast("uint8_t*", ffi.cast("uintptr_t", sdk_base))[i]))
            local lo = bit.band(h, 0xFFFF)
            local hi = bit.rshift(h, 16)
            h = bit.band(lo * 16777619 + bit.lshift(bit.band(hi * 16777619, 0xFFFF), 16), 0xFFFFFFFF)
        end
        return bit.tohex(h)
    end)())
end
::done::
love.filesystem.write("launcher_diag.txt", table.concat(out, "\n") .. "\n")
