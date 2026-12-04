-- fs_offsets.lua — the payload's own SDK map for the FS acquisition.
-- Replaces CivSwitchFS src/core/offsets.js (all values there were Civ7-SDK
-- class-(c) offsets; these are the Balatro-sdk equivalents, located and
-- verified offline against sdk.flat.bin 1.0.1f — see the P2 table in this
-- evidence dir's SUMMARY.md; every RVA below carries a byte gate).
--
-- ROP is GONE: with the launcher's love.ffi.declare (bl/ffi_call.lua) we call
-- functions directly from the main thread, and worker threads run gadget
-- chains built from the launcher's own verified gadgets. The only "gadgets"
-- we still pin are the launcher's (already byte-gated by bl/ffi_call).
--
-- Only the owned 1.0.1f image has an independently checked SDK map. Unknown
-- images fail before any SDK scan or native call. The prior 7 MiB scan had
-- no proven mapped bound and its byte-string/u32 comparison used the wrong
-- endianness, so it was neither a safe nor a working 1.0.1o fallback.
-- No firmware-version gate is imposed; the gate here is the exact game SDK
-- image. The FS boot image itself has not been byte-compared across firmware.
local mem = require("bl.fs_mem")

local M = { err = nil }

-- Pinned RVAs (1.0.1f, sdk.flat.bin sha256 fb425c80…).
-- Anchor: SVC_CreateThread thunk. All others are anchored to it with the
-- relative offsets verified against BOTH games' thunk tables (SUMMARY P2).
local PINNED_101F = {
    anchor          = 0x15f0e8,
    create_thread   = 0x15f0e8,
    start_thread    = 0x15f100,
    exit_thread     = 0x15f108,
    sleep_thread    = 0x15f110,
    get_prio        = 0x15f118,
    set_core_mask   = 0x15f130,
    get_core_mask   = 0x15f138,
    close_handle    = 0x15f1a0,
    wait_sync       = 0x15f1b0,
    connect_named_port = 0x15f1f0,
    send_tls        = 0x15f208,
    send_buf        = 0x15f210,
    get_tick        = 0x12fc00,  -- ns2 fix: was 0x15f258, a `svc #0x28 ; ret`
                                 -- thunk = a thread-killing svc, NOT GetSystemTick
                                 -- (svc #0x28 hard-kills the process on hardware).
                                 -- 0x12fc00 = `mrs x0,cntpct_el0 ; ret` — the real
                                 -- arch-counter read (= armGetSystemTick), no svc.
    wait_address    = 0x15f2d8,
    signal_address  = 0x15f2e0,
    ipc_dispatcher  = 0x145cc0,
    memcpy          = 0x5947b0,
}

-- Byte gates: the exact instruction bytes each pinned function must still
-- carry at runtime before the payload will call it (extracted from
-- sdk.flat.bin; the launcher's own profile gate already pinned memcpy's head).
local GATES_101F = {
    create_thread   = "e00f1ff8010100d4e20340f9410000b9ff430091c0035fd6",
    start_thread    = "210100d4c0035fd6",
    exit_thread     = "410100d4c0035fd6",
    sleep_thread    = "610100d4c0035fd6",
    get_prio        = "e00f1ff8810100d4e20340f9410000b9ff430091c0035fd6",
    set_core_mask   = "a10100d4c0035fd6",
    get_core_mask   = "e007bfa9c10100d4e30340f9610000b9e30740f9620000f9",
    close_handle    = "c10200d4c0035fd6",
    wait_sync       = "e00f1ff8010300d4e20340f9410000b9ff430091c0035fd6",
    connect_named_port = "e00f1ff8e10300d4e20340f9410000b9ff430091c0035fd6",
    send_buf        = "410400d4c0035fd6",
    get_tick        = "20e03bd5c0035fd6",  -- ns2 fix: mrs x0,cntpct_el0 ; ret
    wait_address    = "810600d4c0035fd6",
    signal_address  = "a10600d4c0035fd6",
    ipc_dispatcher  = "fd7bbfa9fd030091e80302aa027c409269d03bd53f0101eb" ..
                      "a0000054e00301aae10308aa4b65009403000014e00302aa" ..
                      "466500940854001229c09e521f01096b68418b524800a072" ..
                      "0801801a1f000071e003881afd7bc1a8c0035fd6",
    memcpy          = "e80301cb0a0940925f0102eb62040054",
}

local BASE_PRESENT_HEAD = "fd7bbea9f44f01a9fd030091e81300b0"

local function bytes_match(addr, hexstr)
    local n = #hexstr / 2
    local got = mem.readHexBytes(addr, n)
    return got == hexstr
end

-- Resolve the payload's SDK map for the running image.
-- info: the launcher's resolve table {version, main_base, sdk_base, off, expect}.
-- Returns a table of ABSOLUTE addresses, or nil, reason.
function M.resolve(info)
    if not (info and info.sdk_base and info.off) then
        return nil, "launcher did not resolve the native image"
    end
    local off, why = M.from_profile(info)
    if not off then return nil, why end
    -- Gate every function we call (fail closed before any transfer).
    local abs = { sdk_base = info.sdk_base, rva = off }
    for name, hexstr in pairs(GATES_101F) do
        local rva = off[name]
        if not rva then return nil, "missing rva " .. name end
        if not bytes_match(info.sdk_base + rva, hexstr) then
            return nil, ("SDK byte gate failed at %s (rva 0x%x)"):format(name, rva)
        end
        abs[name] = info.sdk_base + rva
    end
    abs.off_launcher = info.off  -- launcher gadget RVAs (ctx_restore etc.)
    return abs
end

function M.from_profile(info)
    -- The launcher's byte-verified profile can be 1.0.1f even when the
    -- version.jkr metadata is unfamiliar. Select by that resolved profile,
    -- then verify every pinned SDK instruction below.
    if info and info.off and info.expect and
       info.expect.present_head == BASE_PRESENT_HEAD and
       info.off.ctx_restore == 0x56ee64 and
       info.off.fiber_capture == 0x32d3c and
       info.off.memcpy == PINNED_101F.memcpy then
        return PINNED_101F
    end
    return nil, "unsupported SDK image (exact update map unavailable)"
end

-- Tick frequency: measure it before any FS session or save write. A bad
-- measurement must refuse the race instead of silently using a guessed rate.
function M.calibrate_tick(sleep_fn, tick_fn)
    local samples = {}
    for _ = 1, 3 do
        local t0 = tick_fn()
        sleep_fn(100000000)  -- 100 ms in ns
        local t1 = tick_fn()
        if type(t0) ~= "number" or type(t1) ~= "number" or t1 <= t0 then
            return nil, "non-monotonic system tick"
        end
        local hz = (t1 - t0) * 10
        if hz < 15000000 or hz > 50000000 then
            return nil, "implausible tick frequency"
        end
        samples[#samples + 1] = hz
    end
    table.sort(samples)
    if samples[3] > samples[1] * 1.25 then
        return nil, "unstable tick calibration"
    end
    return math.floor(samples[2])
end

return M
