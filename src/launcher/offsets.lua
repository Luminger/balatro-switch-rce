-- Image-selected offsets, one profile per recovered build. ASLR bases are resolved
-- at runtime; an unfamiliar image is rejected before dereferencing a guessed
-- base. The Switch 1 title running in Switch 2 compatibility mode MAY retain
-- these bytes, but the native Switch 2 release has not been recovered.
--
-- Selection is by main and SDK identity anchors in resolve.lua, never
-- by the version string: a Switch 1 title in Switch 2 compatibility mode can
-- report different metadata while loading the EXACT same image. `versions`
-- is therefore a hint for the log and for tests, not a key.
--
-- Every address a profile names is an RVA into that image. A feature whose
-- offsets a profile does not declare is simply unavailable on that image;
-- that absence is the capability check, not an equality test on some
-- unrelated gadget address.

local M = {}

-- Only the main and SDK identity anchors in each profile's `expect`
-- are compared at boot. Gadget addresses are profile RVAs, not patterns.

-- ===================== per-image profiles =====================

-- Gravity Circuit 1.0.0 and 1.2.1 ship a byte-identical nnSdk 14.3.1.0 NSO,
-- so both profiles below point at one table; only their main module differs.
local GRAVITY_CIRCUIT_SDK = {
    mod0 = 0x8,
    memcpy = 0x589198,

    -- nn::nifm
    nifm_init = 0x398de0,
    nifm_submit_now = 0x399ee0,
    nifm_ip = 0x399b40,

    -- nn::socket
    sock_init = 0x1413c0,
    socket = 0x140f50,
    bind = 0x140e40,
    listen = 0x140ed0,
    accept = 0x140e20,
    recv = 0x140da0,
    send = 0x140de0,
    close = 0x140fa0,
    setsockopt = 0x140ef0,
    poll = 0x140fd0,
    fcntl = 0x141090,
    sock_error = 0x1412c0,

    -- nn::os worker timing primitives
    system_tick = 0x128660,
    thread_sleep = 0x128520,

    -- nn::fs save discovery, commit, and MountTable sentinel. The exported
    -- Register/Find/Unregister wrappers all materialize this BSS object.
    save_find = 0xd9340,
    save_commit = 0x9bd20,
    save_mount_head = 0xcff8f8,

    -- SDK exports consumed by optional launcher subsystems.
    account_user_count = 0x192cb0,
    account_list_users = 0x192d40,
    svc_get_service = 0x140700,
    svc_send_sync = 0x13f2b0,
    svc_close_handle = 0x158ab8,
    svc_wait = 0x158bf0,
    svc_signal = 0x158bf8,
    -- Raw svc #n;ret veneers for native threads. nn::os::CreateThread hangs
    -- in its own bookkeeping when driven this way; svcCreateThread does not.
    svc_create_thread = 0x158a00,
    svc_start_thread = 0x158a18,
    svc_exit_thread = 0x158a20,
    svc_get_priority = 0x158a30,
    svc_get_core_mask = 0x158a50,
    svc_set_core_mask = 0x158a70,
    svc_wait_sync = 0x158ac8,
    light_event_init = 0x123800,
    light_event_signal = 0x123840,
    light_event_wait = 0x1239d0,
    light_event_clear = 0x1239a0,
    light_event_finalize = 0x123830,
    auto_sleep_getter = 0x1acb00,
    -- nn::time::IsInitialized and StandardUserSystemClock::GetCurrentTime.
    time_initialized = 0x3dd990,
    time_now = 0x3e0650,

    -- Reusable frame helpers; native threads use the raw svc veneers above.
    frame_longjmp = 0x5b5534,
    frame_load_table = 0x4adec,
    frame_save_result = 0x18b8b0,
    -- Does not depend on the missing four-arg call4 epilogue. The partial
    -- ctx_restore used with these skips x18/x19; see launcher.frames_ctx.
    frame_ctx_loader = 0x56f260,
    frame_ctx_partial = 0x567304, -- after ctx_restore's x18/x19 load
    frame_capture64 = 0x8fad4,

    barrier = 0x1239bc, -- dmb ish; ret in the identified GC SDK

    -- JankFFI gadgets (from SDK .text)
    thunk_ptr = 0x8962c,
    launder = 0x75500,
    launder_arg1 = 0x38,
    launder_callee = 0x48,
    launder_arg0 = 0x50,

    fiber_switch = 0x12ee80,
    fiber_pop_gp = 0x3ba524,
    fiber_capture = 0x31d6c,
    fiber_capture_callee = 22,

    -- Full-ABI gadgets for ffi_call.lua
    ctx_restore = 0x5672e4,
    ctx_save = 0x567370,
    fp_capture = 0x563658,
}

-- Arco's nnSdk is close to Balatro 1.0.1f's but NOT identical: memcpy, the
-- two context gadgets and fp_capture all sit 0x10 later, while the nifm and
-- socket veneers match. The port's own note claims byte-identity, which
-- these six differences contradict, so the table stays separate and is not
-- aliased onto Balatro's until an image check settles it.
local ARCO_SDK = {
    mod0 = 0x8,
    -- Balatro/GC's sdk had memcpy = 0x5947b0 but that is the thunk's entry; Arco's
    -- dynamic linker resolves the GOT slot straight to the real memcpy body 16
    -- bytes later at 0x5947c0. Verified live against the runtime GOT target with
    -- sys-botbase: peekAbsolute(got_memcpy)[16] == e80301cb0a0940925f0102eb62040054.
    memcpy = 0x5947c0,

    nifm_init = 0x38cca0,
    nifm_submit_now = 0x38dc40,
    nifm_ip = 0x38d9c0,

    sock_init = 0x147b70,
    socket = 0x147700,
    bind = 0x1475f0,
    listen = 0x147680,
    accept = 0x1475d0,
    recv = 0x147550,
    send = 0x147590,
    close = 0x147750,
    setsockopt = 0x1476a0,
    poll = 0x147790,
    fcntl = 0x147840,
    sock_error = 0x147a60,

    -- JankFFI addresses recovered from Arco's pinned SDK image.
    thunk_ptr = 0x8b1ac,
    launder = 0x76410,
    launder_arg1 = 0x38,
    launder_callee = 0x48,
    launder_arg0 = 0x50,

    fiber_switch = 0x135cd4,
    fiber_pop_gp = 0x3aba24,
    fiber_capture = 0x32d3c,
    fiber_capture_callee = 22,

    -- nn::os timing entries in the Arco 16.2.6 SDK.
    thread_sleep = 0x12fd90,
    system_tick = 0x12fc00,

    -- Cross-thread address-arbiter stubs and the profiled barrier RVA.
    svc_wait = 0x15f2d8,
    svc_signal = 0x15f2e0,
    barrier = 0x12b004, -- same exact location in Arco and Balatro f SDKs
    -- Raw svc #n;ret veneers for native threads (nn::os CreateThread hangs).
    svc_create_thread = 0x15f0e8,
    svc_start_thread = 0x15f100,
    svc_exit_thread = 0x15f108,
    svc_get_priority = 0x15f118,
    svc_get_core_mask = 0x15f138,
    svc_set_core_mask = 0x15f158,
    svc_wait_sync = 0x15f1b0,

    -- Full-ABI gadgets for ffi_call.lua.
    ctx_restore = 0x56ee74,
    ctx_save = 0x56ef00,
    fp_capture = 0x56aee8,

    -- Filesystem save discovery and commit.
    save_find = 0xdb7c0,
    save_commit = 0xa05e0,
    -- MountTable sentinel passed by the SDK's Register/Find/Unmount wrappers.
    save_mount_head = 0xce7848,

    -- SDK exports used by optional launcher subsystems.
    auto_sleep_getter = 0x1b1fe0,
    -- nn::time::IsInitialized and StandardUserSystemClock::GetCurrentTime.
    time_initialized = 0x3cd240,
    time_now = 0x3cf724,
    svc_get_service = 0x146ed0,
    svc_send_sync = 0x145cc0,
    svc_close_handle = 0x15f1a0,
    light_event_init = 0x12ae80,
    light_event_wait = 0x12b020,
    light_event_signal = 0x12aec0,
    light_event_clear = 0x12afe0,
    light_event_finalize = 0x12aeb0,
    account_user_count = 0x199740,
    account_list_users = 0x1997d0,

    -- Frame chain RVAs recovered from the pinned SDK image.
    frame_longjmp = 0x5c4534,
    frame_load_table = 0x4bbc8,
    frame_call4 = 0x343df8,
    frame_call_target = 0x78,
    frame_save_result = 0x1922c0,
}

-- One recovered image. `sdk` and the two identity anchors in `expect` are
-- specific to this profile. A missing offset means the feature is absent;
-- `versions` is empty where there is no version file to read.
---@class launcher.offsets.profile
---@field id string             profile id, e.g. "balatro-1.0.1o"
---@field game string           game key, e.g. "balatro"; cross-checked against games.py
---@field display string        human-readable name for the log banner
---@field versions string[]     version strings that load this image; a hint, never a key
---@field identity string       save identity directory the title sets
---@field app_id integer        application id a save belongs to (the base id, not an update's)
---@field present integer       RVA of love.graphics.present in the main module
---@field mod0 integer          RVA of the main module's MOD0 header
---@field got_memcpy integer    RVA of the main module's memcpy GOT slot
---@field sdk table             the image's nnSdk offsets, by key
---@field expect table?         expected code bytes at present/memcpy, plus optional present tail

---@type launcher.offsets.profile[]
M.profiles = {
    {
        id = "balatro-1.0.1o",
        game = "balatro",
        -- Save-root directory for FS access and archives, not a game detector.
        -- build.py cross-checks it against games.py.
        identity = ".lovegame",
        -- The application id a save belongs to; build.py cross-checks it
        -- against games.py, like the identity above.
        app_id = 0x0100CD801CE5E000,
        display = "Balatro 1.0.1o",
        versions = { "1.0.1o-FULL" },

        present = 0x2b1030,
        mod0 = 0x374060,
        got_memcpy = 0x4d7040,
        sdk = {
            mod0 = 0x602010,
            memcpy = 0x5224e0,

            nifm_init = 0x3a3100, -- nn::nifm::Initialize
            nifm_submit_now = 0x3a4130, -- nn::nifm::SubmitNetworkRequest
            nifm_ip = 0x3a3e50, -- nn::nifm::GetCurrentPrimaryIpAddress(nn::socket::InAddr*)

            sock_init = 0x5ec1c0,
            socket = 0x5ebda0,
            bind = 0x5ebc20,
            listen = 0x5ebd00,
            accept = 0x5ebbf0,
            recv = 0x5ebb30,
            send = 0x5ebb90,
            close = 0x5ebe00,
            setsockopt = 0x5ebd20,
            poll = 0x5ebe50,
            fcntl = 0x5ebe80,
            sock_error = 0x5ec020,

            thunk_ptr = 0x8dfac,
            launder = 0x78a14,
            launder_arg1 = 0x38,
            launder_callee = 0x48,
            launder_arg0 = 0x50,

            fiber_switch = 0x13d3b4,
            fiber_pop_gp = 0x3d9e54,
            fiber_capture = 0x34db0,
            fiber_capture_callee = 21,

            -- Full-ABI pair for launcher.native_call: sets/saves x0..x7 + d0..d7 + SP,
            -- plus the only clean post-blr d0 spill in this image. Gadgets are
            -- byte-identical to 1.0.1f; these offsets were located by exact
            -- byte search in ghidra nintendo:/balatro-1.0.1o/ea901c316f140da5.
            ctx_restore = 0x5e17a4,
            ctx_save = 0x5e1830,
            fp_capture = 0x5ddd08,

            -- Cross-thread `svc #n; ret` stubs and profiled barrier.
            svc_wait = 0x168d1c,
            svc_signal = 0x168d24,
            barrier = 0x132664, -- dmb ish; ret in the pinned 1.0.1o SDK
            -- Raw svc veneers for native threads (nn::os CreateThread hangs).
            svc_create_thread = 0x168b2c,
            svc_start_thread = 0x168b44,
            svc_exit_thread = 0x168b4c,
            svc_get_priority = 0x168b5c,
            svc_get_core_mask = 0x168b7c,
            svc_set_core_mask = 0x168b9c,
            svc_wait_sync = 0x168bf4,

            -- Durable stage records use this selected SDK's Find/Commit RVAs.
            save_find = 0xaaf10,
            save_commit = 0xa3e30,
            save_mount_head = 0xb35870,

            -- nn::oe GetSelfController, for the applet auto-sleep section.
            auto_sleep_getter = 0x5eefb0,
            -- nn::time::IsInitialized and
            -- StandardUserSystemClock::GetCurrentTime.
            time_initialized = 0x3e69b0,
            time_now = 0x3e8ccc,

            -- Service IPC: acquire a session, send a request on it, close
            -- it. Everything in launcher/service.lua rides these three.
            svc_get_service = 0x14cc90,
            svc_send_sync = 0x14ba90,
            svc_close_handle = 0x168be4,

            -- nn::account, for the per-user save survey.
            -- nn::os LightEvent, for a role barrier.
            light_event_init = 0x1324e0,
            light_event_wait = 0x132680,
            light_event_signal = 0x132520,
            light_event_clear = 0x132640,
            light_event_finalize = 0x132510,

            account_user_count = 0x1a3330,
            account_list_users = 0x1a33c0,

            -- Native worker frames: a chain of SDK calls executed with no
            -- interpreter in the loop. See launcher/frames.lua.
            frame_longjmp = 0x5511b4,
            frame_load_table = 0x4e094,
            frame_call4 = 0x359b88,
            frame_save_result = 0x19bcc0,
            thread_sleep = 0x137100,
            system_tick = 0x137240,
        },
        expect = {
            present_head = "fd7bbea9f44f01a9fd03009128110090",
            memcpy_head = "ec0301cb8a0940924b000aeb69040054",
        },
    
    },
    {
        id = "balatro-1.0.1f",
        game = "balatro",
        -- Save-root directory for FS access and archives, not a game detector.
        -- build.py cross-checks it against games.py.
        identity = ".lovegame",
        app_id = 0x0100CD801CE5E000,
        display = "Balatro 1.0.1f",
        -- 0.9.2i-FULL reports a different version string and loads this image.
        versions = { "1.0.1f-FULL", "0.9.2i-FULL" },

        present = 0x2aff80,
        mod0 = 0x8,
        got_memcpy = 0x52b9c0,
        sdk = {
            mod0 = 0x8,
            memcpy = 0x5947b0, -- resolves sdk base from main's memcpy GOT

            -- nn::nifm
            nifm_init = 0x38cca0,
            nifm_submit_now = 0x38dc40,
            nifm_ip = 0x38d9c0,

            -- nn::socket export branches; dynamically resolved PLT veneers
            sock_init = 0x147b70, -- Initialize(void*,ulong,ulong,int)
            socket = 0x147700,
            bind = 0x1475f0,
            listen = 0x147680,
            accept = 0x1475d0,
            recv = 0x147550,
            send = 0x147590,
            close = 0x147750,
            setsockopt = 0x1476a0,
            poll = 0x147790,
            fcntl = 0x147840,
            sock_error = 0x147a60,

            -- LuaJIT BC_FUNCC -> established Switch 1 tail thunk ->
            -- zero-result launderer. The borrowed L+0x18 field is gclist;
            -- GC lifetime safety under sustained polling is still under
            -- investigation despite the earlier live server success.
            thunk_ptr = 0x8b1ac,
            launder = 0x76410,
            launder_arg1 = 0x38,   -- ctrl field; must be nonzero
            launder_callee = 0x48,
            launder_arg0 = 0x50,

            -- Same-invocation fiber switch, x0..x7 GP pop, x0 capture.
            -- Consumed by launcher/native_call.lua's chain.
            -- Offline exact-SDK replay checks their consumed instructions.
            fiber_switch = 0x135cd4,
            fiber_pop_gp = 0x3aba24,
            fiber_capture = 0x32d3c,
            fiber_capture_callee = 22,

            -- Full-ABI pair for launcher.native_call. ctx_restore loads x2..x15,
            -- x18..x29, x30 = ctx+0x100, d0..d31 = ctx+0x110.., SP = ctx+0xf8
            -- then rets: one gadget sets every AAPCS64 argument register and
            -- the stack pointer. ctx_save is its counterpart, called once to
            -- snapshot the live x18/x29. fp_capture spills the raw d0 return.
            ctx_restore = 0x56ee64,
            ctx_save = 0x56eef0,
            fp_capture = 0x56aed8,

            -- The pinned f SDK shares Arco's worker timing, address-arbiter
            -- stubs, barrier and thread lifecycle entry points at these RVAs.
            system_tick = 0x12fc00,
            thread_sleep = 0x12fd90,
            svc_wait = 0x15f2d8,
            svc_signal = 0x15f2e0,
            svc_close_handle = 0x15f1a0,
            barrier = 0x12b004,
            -- Raw svc #n;ret veneers for native threads (nn::os CreateThread hangs).
            svc_create_thread = 0x15f0e8,
            svc_start_thread = 0x15f100,
            svc_exit_thread = 0x15f108,
            svc_get_priority = 0x15f118,
            svc_get_core_mask = 0x15f138,
            svc_set_core_mask = 0x15f158,
            svc_wait_sync = 0x15f1b0,

            -- Service IPC, account survey and the save mount table, byte-
            -- symbol verified in the pinned f SDK and identical to Arco's
            -- (nn::sm::GetServiceHandle, nn::sf::hipc::SendSyncRequest,
            -- nn::account::GetUserCount/ListAllUsers). f's circular mount
            -- list closes at head+8, so it declares that sentinel delta.
            svc_get_service = 0x146ed0,
            svc_send_sync = 0x145cc0,
            account_user_count = 0x199740,
            account_list_users = 0x1997d0,
            save_mount_head = 0xce7840,
            save_mount_sentinel = 8,
            -- Durable stage records: nn::fs::detail::Find and
            -- FileSystemAccessor::Commit, symbol-resolved in the pinned f SDK.
            save_find = 0xa7540,
            save_commit = 0xa05e0,
            -- nn::time::IsInitialized and
            -- StandardUserSystemClock::GetCurrentTime.
            time_initialized = 0x3cd230,
            time_now = 0x3cf714,

            -- Exact-image match to Arco's full-width call4 and supporting
            -- epilogues. The table target is at +0x78, NOT the older +0x80.
            frame_longjmp = 0x5c4534,
            frame_load_table = 0x4bbc8,
            frame_call4 = 0x343df8,
            frame_call_target = 0x78,
            frame_save_result = 0x1922c0,
        },
        expect = {
            -- The valid function pointer is checked BEFORE subtracting
            -- present and reading a potentially unmapped guessed base.
            present_head = "fd7bbea9f44f01a9fd030091e81300b0",
            memcpy_head = "e80301cb0a0940925f0102eb62040054",
        },
    },
    {
        id = "gravity-circuit-v1.0",
        game = "gravity-circuit",
        display = "Gravity Circuit 1.0.0",
        versions = {},                      -- no romfs version file to read
        identity = ".Gravity Circuit",
        app_id = 0x01008D9019128000,
        present = 0x239360,
        mod0 = 0x8,
        got_memcpy = 0x51a6e8,
        sdk = GRAVITY_CIRCUIT_SDK,
        expect = {
            present_head = "fd7bbea9f44f01a9fd030091081700d0",
            -- The Japanese edition shares this first instruction range
            -- at RVA +0x10. Their first differing instruction is at +0x64.
            present_tail_offset = 0x64,
            present_tail = "eb54f7979ab60494",
            memcpy_head = "e80301cb090940923f0102eb22040054",
        },
    },
    {
        id = "gravity-circuit-v1.2.1",
        game = "gravity-circuit",
        display = "Gravity Circuit 1.2.1",
        versions = {},
        identity = ".Gravity Circuit",
        app_id = 0x01008D9019128000,
        present = 0x289c40,
        mod0 = 0x8,
        got_memcpy = 0x54d9e0,
        sdk = GRAVITY_CIRCUIT_SDK,
        expect = {
            present_head = "fd7bbea9f44f01a9fd030091481600d0",
            memcpy_head = "e80301cb090940923f0102eb22040054",
        },
    },
    {
        -- The Japanese 1.0.8 image, recovered from a cartridge, is a
        -- distinct application with a 4 MiB/1 MiB save. Its nnSdk is
        -- SHA-identical to the Western build, but main differs: present
        -- moved 0x10 bytes. Do not assume a later JP update has these bytes.
        id = "gravity-circuit-japan-v1.0.8",
        game = "gravity-circuit-japan",
        display = "Gravity Circuit 1.0.8 (Japan)",
        versions = {},
        identity = ".Gravity Circuit",
        app_id = 0x010030F01AF7E000,
        present = 0x239370,
        mod0 = 0x8,
        got_memcpy = 0x51a6e8,
        sdk = GRAVITY_CIRCUIT_SDK,
        expect = {
            present_head = "fd7bbea9f44f01a9fd030091081700d0",
            present_tail_offset = 0x64,
            present_tail = "e754f7979ab60494",
            memcpy_head = "e80301cb090940923f0102eb22040054",
        },
    },
    {
        -- The v0 base (0100E6601ACB6000) and the v1.2.0 update
        -- (0100E6601ACB6800) ship byte-identical main and sdk NSOs, so one
        -- profile covers both.
        id = "arco-v0+v1.2.0",
        game = "arco",
        display = "Arco",
        versions = {},
        identity = ".arco",
        -- The v1.2.0 update is a separate id (0x0100E6601ACB6800), but a
        -- save belongs to the base application, which is this one.
        app_id = 0x0100E6601ACB6000,
        present = 0x2cb800,
        mod0 = 0x8,
        got_memcpy = 0x550c18,
        sdk = ARCO_SDK,
        expect = {
            present_head = "fd7bbea9f44f01a9fd030091281400d0",
            memcpy_head = "e80301cb0a0940925f0102eb62040054",
        },
    },
}

-- Offset-only capability check after resolve.lua has identified BOTH the
-- main code anchor and the SDK reached through its GOT. No gadget bytes are
-- read here; an image either selected this exact profile or did not.
---@param info table? resolved profile with sdk_base and off
---@param keys string[] offset names a feature consumes
---@return boolean available
---@return string? reason
function M.require(info, keys)
    if not (info and info.sdk_base and info.off) then
        return false, "unresolved image"
    end
    for _, key in ipairs(keys) do
        if type(info.off[key]) ~= "number" then
            return false, ("this image declares no %s offset"):format(key)
        end
    end
    return true
end

---@param id string profile id, e.g. "balatro-1.0.1o"
---@return launcher.offsets.profile? profile nil when no profile declares that id
function M.by_id(id)
    for _, profile in ipairs(M.profiles) do
        if profile.id == id then return profile end
    end
    return nil
end

-- Version strings are hints, so several may map to one image and an unknown
-- string maps to none. Callers must not treat a hit here as proof of the
-- running image; only the main/SDK identity check in resolve.lua does that.
---@param version string? romfs version string
---@return launcher.offsets.profile? profile nil when no profile names that string
function M.for_version(version)
    if type(version) ~= "string" then return nil end
    for _, profile in ipairs(M.profiles) do
        for _, known in ipairs(profile.versions or {}) do
            if known == version then return profile end
        end
    end
    return nil
end

return M
