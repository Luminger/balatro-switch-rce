-- Exact-image offsets, one profile per recovered image. ASLR bases are resolved
-- at runtime; an unfamiliar image is rejected before dereferencing a guessed
-- base. The Switch 1 title running in Switch 2 compatibility mode MAY retain
-- these bytes, but the native Switch 2 release has not been recovered.
--
-- Selection is by code signature in declared order (see resolve.lua), never
-- by the version string: a Switch 1 title in Switch 2 compatibility mode can
-- report different metadata while loading the EXACT same image. `versions`
-- is therefore a hint for the log and for tests, not a key.
--
-- Every address a profile names is an RVA into that image. A feature whose
-- offsets a profile does not declare is simply unavailable on that image;
-- that absence is the capability check, not an equality test on some
-- unrelated gadget address.

local bytes = require("launcher.bytes")

local M = {}

-- ===================== shared signature library =====================
--
-- Expected code bytes, keyed by the gadget or stub a module asks for. These
-- are properties of the compiled code, not of an address, so images that
-- ship the same gadget share one entry and nothing is duplicated per image.
--
-- Every entry is a LIST of accepted encodings. A gadget that was recompiled
-- between builds therefore widens by one string instead of by a looser
-- check, and each profile still has to name the address where its own
-- encoding lives. The modules declare WHICH keys they need (see
-- native_call.lua's CHAIN); this table declares WHAT each one must contain.

M.signatures = {
    -- ldp x2..x15, x18..x29, x30 from ctx+0x100, d0..d31 from ctx+0x110,
    -- x16=ctx+0xf8, x0/x1=ctx+0, mov sp,x16, ret
    ctx_restore = { "020c41a9041442a9061c43a9082444a90a2c45a90c3446a90e3c47a9124c49a914544aa9165c4ba918644ca91a6c4da91c744ea91e8040f90004516d020c526d0414536d061c546d0824556d0a2c566d0c34576d0e3c586d1044596d124c5a6d14545b6d165c5c6d18645d6d1a6c5e6d1c745f6d1e0041fd1f0441fd107c40f9000440a91f020091c0035fd6" },
    -- the save counterpart: stp x0..x29 pairs, str x30 at +0xf0,
    -- mov x1,sp; str x1,[x0,#0xf8]; str x30,[x0,#0x100]; stp d0,d1,[x0,#0x110]
    ctx_save = { "000400a9020c01a9041402a9061c03a9082404a90a2c05a90c3406a90e3c07a9104408a9124c09a914540aa9165c0ba918640ca91a6c0da91c740ea91e7800f9e1030091017c00f91e8000f90004116d" },
    -- ldr x8,[x8,#0x30]; blr x8; mov w0,wzr; str d0,[x19]; epilogue
    fp_capture = { "081940f900013fd6e0031f2a600200fdf44f42a9f50b40f9fd7bc3a8c0035fd6" },
    -- complete consumed range, not a prefix: the final SP restore
    -- and RET must match, or a positive preflight would still enter a chain
    -- that cannot return
    fiber_switch = { "ffc303d1020080d2e24f00a9f45701a9f65f02a9f86703a9fa6f04a9fc7705a9fe0b06a9e8a703adeaaf04adecb705adeebf06ade2030091020000f9220040f95f000091e04f40a9f45741a9f65f42a9f86743a9fa6f44a9fc7745a9fe3340f9e8a743adeaaf44adecb745adeebf46adffc30391c0035fd6" },
    -- x0..x7 pop window and its RET
    fiber_pop_gp = { "e00740a9e20f41a9e41742a9e61f43a9fd7b44a9ff4301911f2003d5c0035fd6" },
    -- BC_FUNCC tail thunk. The movz constants differ between SDK
    -- builds, so ports add their encodings here rather than loosening a gate
    thunk_ptr = { "000c40f90207805203018052080040f9040d40f980001fd6" },
    -- integer-return capture, recompiled between builds:
    -- blr x22 (1.0.1f) or blr x21 (1.0.1o)
    fiber_capture = {
        "c0023fd6600a00f9f44f42a9f65741a9fd7bc3a8c0035fd6",
        "a0023fd6600a00f9f44f42a9f65741a9fd7bc3a8c0035fd6",
    },
    -- the zero-result launderer: two compilations, identical contract
    -- (x1 from ctrl+0x38, callee from ctrl+0x48, x0 from ctrl+0x50)
    launder = {
        "fd7bbea9f30b00f9fd030091a00100b4011c40f9f30300aa410100b4682640f9080100b4602a40f900013fd6e0031f2a7f1e00f9f30b40f9fd7bc2a8c0035fd6",
        "fd7bbea9f30b00f9fd030091011c40f9f30300aa810100b4682640f9480100b4602a40f900013fd6e0031f2a7f1e00f9f30b40f9fd7bc2a8c0035fd620008012",
    },
    -- `dmb ish; ret`, located by scan because an ordinary
    -- compiler-emitted sequence carries no meaning in its position
    barrier = { "bf3b03d5c0035fd6" },
    -- `svc #0x34; ret` - svcWaitForAddress
    svc_wait = { "810600d4c0035fd6" },
    -- `svc #0x35; ret` - svcSignalToAddress
    svc_signal = { "a10600d4c0035fd6" },
    -- the Find prologue that proves the SDK build
    save_find = { "e20301aae10300aa405400f000c0219134f41414" },
    -- the Commit prologue that proves the function
    save_commit = { "fd7bbda9f65701a9f44f02a9fd030091" },
    -- GetSelfController head
    auto_sleep_getter = { "f0290090115a45f9" },

    -- sm GetServiceHandle wrapper: the whole prologue and both exit paths,
    -- because a mis-selected neighbour here would hand out a live handle
    svc_get_service = { "fd7bbea9f44f01a9fd030091f30300aa020100b4280040395f0400f181050054ed031faaeb031faaea031faa05000014ed031faaeb031faaea031faae8031f2ae9031faaec031faaee031faaef031faae803082a6b010daa74d03bd5490109aa690109aa08010caa280108aac9010faa080109aa290280d24900c0f2892200a948500090009d45b9cd6f0094a0000034680200b9f44f41a9fd7bc2a8c0035fd6280280d22800c0f20800f0f2880200f908048052880a00b988824129680200b9f44f41a9fd7bc2a8c0035fd6290440395f0c00f129dd78d3030100542a0840395f0c00f14abd70d301010054ed031faaeb031faad4ffff17ed031faaeb031faaea031faad0ffff172b0c40395f1400f16c9d68d3e30000542b1040395f1400f16b7d60d3c1000054ed031faac7ffff17ed031faaeb031faac4ffff172d1440395f1c00f1ae5d58d3030100542d1840395f1c00f1ad3d50d3a0f7ff542f1c4039ef1d48d3bbffff17ed031faab8ffff17" },
    -- svcSendSyncRequestWithUserBuffer wrapper
    svc_send_sync = { "fd7bbfa9fd030091e80302aa027c409269d03bd53f0101eba0000054e00301aae10308aa6874009403000014e00302aa637400940854001229c09e521f01096b68418b524800a0720001801afd7bc1a8c0035fd6" },
    -- `svc #0x16; ret` - svcCloseHandle
    svc_close_handle = { "c10200d4c0035fd6" },
    -- nn::account::GetUserCount
    -- nn::os LightEvent: the blocking wait a role parks on, and the
    -- signal that releases every parked role at once. A frame is a
    -- linear chain and cannot poll, so this is the only way a role's
    -- schedule can start from a shared moment rather than from
    -- whenever its own thread happened to begin.
    light_event_init = { "280080525f04007108040039e8179f1a3f000072080000394800805208119f1a080400b9c0035fd6" },
    light_event_wait = { "ff0301d1fd7b01a9f65702a9f44f03a9fd430091f30300aa6846403848050034350080521400809236409f5268fedf88c80100351b0000141f2003d51f2003d5e00313aa4100805222008052e30314aa93d90094085400121f01166be106005468fedf88e80100341f050071a0feff541f090071610400541f2003d51f2003d568fe5f881f090071610100547ffe088888ffff352b0000141f2003d51f2003d568fe5f888800003575fe0888a8ffff35e4ffff175f3f03d568fedf8868fdff35f8ffff172800805269fedf882901003569fe5f888900003568fe0988a9ffff35090000145f3f03d569fedf8829ffff343f050071800000543f0900712002005498c8129403008092e00313aa410080522200805262d900940854001229409f521f01096be0000054a0c31fb8a0000034a01300d187cf1294e00b00b9e0000035bf3b03d5f44f43a9f65742a9fd7b41a9ff030191c0035fd6e02300917dcf1294" },
    light_event_signal = { "ff0301d1fd7b01a9f65702a9f44f03a9fd430091f30300aa68464038e80200345400805235409f52bf3b03d5680240b9c80100341f05007101050054e00313aa410080522200805223008052eed90094085400121f01156b80feff542200001474fe0888c804003468fe5f88a8ffff345f3f03d5edffff17550080521400801236409f52bf3b03d5680240b9e80100341f05007121020054e00313aa2100805222008052e303142ad7d90094085400121f01166b80feff540f0000141f2003d575fe0888c801003468fe5f88a8ffff345f3f03d5ecffff171f09007100010054f8c81294e00b00b9a0000034e0230091f0cf1294a0c31fb8c0000035f44f43a9f65742a9fd7b41a9ff030191c0035fd6a01300d1e7cf1294" },
    light_event_clear = { "08100091bf3b03d51f2003d51f2003d509fd5f883f090071a10000541ffd098889ffff35bf3b03d5c0035fd65f3f03d5bf3b03d5c0035fd6" },
    light_event_finalize = { "1f040039c0035fd6" },

    account_user_count = { "fd7bbea9f30b00f9fd030091f30300aa7c2c1194080040f9a1730091081140f900013fd680000034f30b40f9fd7bc2a8c0035fd6a81f40b9680200b9f30b40f9fd7bc2a8c0035fd6" },
    -- nn::account::ListAllUsers. The SDK builds the output C descriptor
    -- itself, which is why listing goes through this wrapper rather than
    -- hand-rolled account IPC
    account_list_users = { "ff0303d1fd7b09a9f55300f9f44f0ba9fd430291f503022af40301aaf30300aa542c1194e803009109018052a14300d1a8273fa9080040f9081940f900013fd6c0000034f44f4ba9f55340f9fd7b49a9ff030391c0035fd6e82740a9080109aabf7f3fa9880400b4e82741a9080109aac80200b4e82742a9080109aaa80200b4e82743a9080109aa880200b4e82744a9080109aa680200b4e82745a9080109aa480200b4e82746a9080109aa280200b4e82747a9080109aa1f0100f1e80080520805881a0c000014280080520a000014480080520800001468008052060000148800805204000014a800805202000014c8008052bf060071cb0400541f01156bea03152a09b1951abf06007161000054eb031faa15000014eb031faa4c797f928d420091ee030091af4300d11f2003d57f0109eb70050091d1410091d2318f9a1f0209eb6b09009130328f9a514a40a9ce810091b1493fa9114240a97f010cebb14182a861feff544a0100366aed7cd3ec0300917f0109eb8c010a8ba94300d18a020a8b8931899a2b2540a94b2500a9e0031f2a680200b9f44f4ba9f55340f9fd7b49a9ff030391c0035fd6" },

    -- nn::os::CreateThread. Returns a TAGGED pointer on this
    -- image, block|7, so an 8-alignment assertion on the result is wrong here
    thread_create = { "ff4302d1fd7b04a9f92b00f9f85f06a9f65707a9f44f08a9fd030191f50303aaf60302aaf40301aaf30300aa810000b5e0230091f4230091ee000094881e40b91f050071480d005401010054882240b91f050071c80c0054882640b9081500511f7d0071480c0054880240f9d80280521f0540f1e30b0054092d4092a90b00b5980a40f91f2f40f2210b0054971640f9d70000b48f9212941f0017ea800a0054880240f9980a40f91f0100f1090088522900a0723901889af80000b401648152000180525ba51294f70300aa000100b550000014210740910000825255a51294800900b4f70300aa18044091e0820c91e1031f2aff22067902008152ff4a0c39ff620c3927861294881e40b9ff7e1ca91f050071ffea00f9a1000054882640b9890480522501084b040000145195129434a31294e503002a1f2003d521070010e00317aae20317aae30318aae40319aa1892129420060035981640f9d80000b45c9212940200188a01008012e00317aa44a31294080a8052f6561ca9e8460c3928008052e8420c39881a40b91f05007161010054e00317aaae02009400010034f803002ae00317aaff420c39f5911294e00317aa578a12940e000014e00317aaf4420c914704009472030094e84e208be00317aa144100f9fa911294e80a40b2f8031f2a680200f902000014d8028052e003182af44f48a9f65747a9f92b40f9f85f46a9fd7b44a9ff430291c0035fd678018052f7ffff1778018052e5ffff17" },
    -- nn::os::WaitThread; a joined thread pointer is dead and is
    -- not an identity afterwards
    thread_join = { "e803202a1f0940f261020054fd7bbea9f44f01a9fd030091f30301aa14f07d92d49412941f0014eba001005488420c914a008052097d5f083f050071810100540a7d0b088bffff352a0080526a01003612000014c0028052c0035fd660048052f44f41a9fd7bc2a8c0035fd6ea031f2a5f3f03d53f0100373f110071e1010054a90080520a7d5f085f11007141010054097d0a088affff35e00314aae10313aabc030094e0031f2af44f41a9fd7bc2a8c0035fd65f3f03d5c0028052f44f41a9fd7bc2a8c0035fd6" },
    -- nn::os::DestroyThread
    thread_exit = { "fd7bbea9f30b00f9fd030091f30300aaf494129468d03bd5493d00b029810f9108f140f91f0100f1041149fac000005408054039090840b2081d00121f4101712001809ae803202a1f0940f28100005408f07d9209494c394900003599851294006107912100805213e900f945891294" },
    -- the entry point a frame thread starts at: it restores a
    -- whole saved register state, which is what makes a frame a frame
    frame_longjmp = { "135040a9155841a9176042a9196843a91b7044a91d7845a9023440f95f0000910824476d0a2c486d0c34496d0e3c4a6d3f00007120149f1ac0031fd6" },
    -- x8 = *table; pops the next table and two arguments
    frame_load_table = { "a80240f90041348bf44f42a9f50b40f9fd7bc3a8c0035fd6" },
    -- calls (*(x8 + 0x70))(x25, x21, x20, x19) and pops the next
    -- step's state - which is why the call target sits at table + 0x80
    frame_call4 = { "e00319aae10315aae20314aae30313aae7031faa083940f900013fd6f44f4ea9f6574da9f85f4ca9fa674ba9fd7b4aa9ffc30391c0035fd6" },
    -- *x19 = x0, then returns into the next step
    frame_save_result = { "600200f9f30b40f9fd7bc2a8c0035fd6" },
    -- nn::os::TryWaitThread; unmaps the alias stack when it
    -- reports the thread has exited
    thread_try_wait = { "484f00f0e10300aa084141f900c10391accf1214" },
    -- nn::os::SleepThread, in nanoseconds
    thread_sleep = { "b0cf1214" },
    -- nn::os::GetSystemTick, for measuring without a native call
    -- per sample
    system_tick = { "20e03bd5c0035fd6" },
    -- memcpy's body, which a frame's dynamic argument copies through. The
    -- address was declared without a signature, so the gate refused it -
    -- correctly, since it fails closed - and every frame that needs a
    -- dynamic argument lost its copy without anything saying why. Read off
    -- the running image at the declared address, per SDK build.
    memcpy = { "ec0301cb8a0940924b000aeb69040054",
               "e80301cb0a0940925f0102eb62040054" },
}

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

    -- JankFFI gadgets (from SDK .text)
    thunk_ptr = 0x8962c,
    launder = 0x75500,
    launder_arg1 = 0x38,
    launder_callee = 0x48,
    launder_arg0 = 0x50,

    fiber_switch = 0x12ee80,
    fiber_pop_gp = 0x3ba524,
    fiber_capture = 0x31d6c,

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

    -- JankFFI gadgets (verified by byte-signature scan of arco_sdk.bin).
    thunk_ptr = 0x8b1ac,
    launder = 0x76410,
    launder_arg1 = 0x38,
    launder_callee = 0x48,
    launder_arg0 = 0x50,

    fiber_switch = 0x135cd4,
    fiber_pop_gp = 0x3aba24,
    fiber_capture = 0x32d3c,

    -- Full-ABI gadgets for ffi_call.lua.
    ctx_restore = 0x56ee74,
    ctx_save = 0x56ef00,
    fp_capture = 0x56aee8,
}

-- One recovered image. `sdk`, `expect` and `signatures` are this image's own
-- and are never read for another: resolve.lua copies the selected profile's
-- tables into the resolved image the native modules are held to.
--
-- A field a profile omits is a feature that image does not have. `signatures`
-- is present only where a port ships an encoding the shared library does not
-- accept, and `versions` is empty where there is no version file to read.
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
---@field expect table?         expected code bytes at present and memcpy, by key
---@field signatures table?     per-image accepted encodings REPLACING the shared list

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

            -- Full-ABI pair for launcher.native_call: sets/saves x0..x7 + d0..d7 + SP,
            -- plus the only clean post-blr d0 spill in this image. Gadgets are
            -- byte-identical to 1.0.1f; these offsets were located by exact
            -- byte search in ghidra nintendo:/balatro-1.0.1o/ea901c316f140da5.
            ctx_restore = 0x5e17a4,
            ctx_save = 0x5e1830,
            fp_capture = 0x5ddd08,

            -- Cross-thread primitives: `svc #n; ret` stubs. Only this image
            -- has them recovered, so worker threads are unavailable on
            -- 1.0.1f and the host falls back to serving on the main thread.
            svc_wait = 0x168d1c,
            svc_signal = 0x168d24,
            -- How far the `dmb ish; ret` scan may read. Sized to this
            -- image's text; a limit from a larger image would read off the
            -- end of a smaller mapping.
            sdk_scan_limit = 0x601a40,

            -- Durable stage records: the Find signature proves the build;
            -- Commit is the call on this exact image.
            save_find = 0xaaf10,
            save_commit = 0xa3e30,
            save_mount_head = 0xb35870,

            -- nn::oe GetSelfController, for the applet auto-sleep section.
            auto_sleep_getter = 0x5eefb0,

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

            -- What one of those LightEvents occupies, and where the three
            -- bytes a wave judges a gate on sit. This SDK's event is a
            -- lock-free eight-byte record: Init writes the marker at +1 and
            -- the auto-clear flag at +0, and the signal state is a word at
            -- +4 that holds 0 until signalled, then 1 or 2. Sixteen is the
            -- stride a wave has always reserved for it.
            light_event_stride = 16,
            light_event_auto_clear = 0,
            light_event_initialized = 1,
            light_event_state = 4,

            account_user_count = 0x1a3330,
            account_list_users = 0x1a33c0,

            -- Native worker frames: a chain of SDK calls executed with no
            -- interpreter in the loop. See launcher/frames.lua.
            thread_create = 0x142180,
            thread_join = 0x142480,
            thread_exit = 0x142410,
            frame_longjmp = 0x5511b4,
            frame_load_table = 0x4e094,
            frame_call4 = 0x359b88,
            frame_save_result = 0x19bcc0,
            thread_try_wait = 0x137110,
            thread_sleep = 0x137100,
            frame_call_target = 0x80, -- call4 reads x8+0x70; table pointer is +0x10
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
            -- ffi_call.lua validates the full consumed code bytes.
            fiber_switch = 0x135cd4,
            fiber_pop_gp = 0x3aba24,
            fiber_capture = 0x32d3c,

            -- Full-ABI pair for launcher.native_call. ctx_restore loads x2..x15,
            -- x18..x29, x30 = ctx+0x100, d0..d31 = ctx+0x110.., SP = ctx+0xf8
            -- then rets: one gadget sets every AAPCS64 argument register and
            -- the stack pointer. ctx_save is its counterpart, called once to
            -- snapshot the live x18/x29. fp_capture spills the raw d0 return.
            ctx_restore = 0x56ee64,
            ctx_save = 0x56eef0,
            fp_capture = 0x56aed8,

            -- Live-read on 1.0.1f: svc #0x34; ret and svc #0x35; ret.
            -- sync.bind still gates all three byte sequences before
            -- declaring a native call.
            svc_wait = 0x15f2d8,
            svc_signal = 0x15f2e0,
            -- The image's own text extent, as on 1.0.1o: the SDK module's
            -- text segment is 0x5e78e0 bytes, so that is the last offset a
            -- call target may have. It was 0x160000, a barrier-scan bound,
            -- which put the wave's memcpy (+0x5947b0) and the frame gadgets
            -- (+0x5c4534) "outside the qualified SDK text". The barrier
            -- scan stops at its first match (+0x12b004, among four inside
            -- the old bound), so widening this moves nothing there.
            sdk_scan_limit = 0x5e78e0,

            -- Read-only 1.0.1f mount census found one save mount at this
            -- head. This image's circular list closes at head+8.
            save_mount_head = 0xce7840,
            save_mount_sentinel = 8,

            -- Live byte-verified 1.0.1f service IPC path. The GetService
            -- wrapper and user-buffer dispatcher have this image's own
            -- encodings; service.open checks all three before any call.
            svc_get_service = 0x146ed0,
            svc_send_sync = 0x145cc0,
            svc_close_handle = 0x15f1a0,

            -- Byte-verified 1.0.1f native frame and thread entries.
            -- call4 reads x8+0x68, so its table target is +0x78.
            frame_longjmp = 0x5c4534,
            frame_load_table = 0x4bbc8,
            frame_call4 = 0x343df8,
            frame_save_result = 0x1922c0,
            thread_create = 0x13a9b0,
            thread_join = 0x13acc0,
            thread_exit = 0x13ac50,
            thread_try_wait = 0x12fad0,
            thread_sleep = 0x12fac0,
            system_tick = 0x12fc00, -- live byte-verified GetSystemTick
            frame_call_target = 0x78,

            -- Captured 1.0.1f LightEvent entries, byte-gated at attach.
            light_event_init = 0x12ab70,
            light_event_wait = 0x12acb0,
            light_event_signal = 0x12abe0,
            light_event_finalize = 0x12abd0,
            light_event_clear = 0x12ac80,

            -- The f LightEvent is another structure, not the o one moved: a
            -- lock-based record. Decoded from the encodings gated above -
            -- Init sets up what sits at +0x1c and +0x20, Signal and Clear
            -- take the +0x1c one as a mutex and signal the +0x20 one as a
            -- condvar, state is a byte at +0x10 and auto-clear a byte at
            -- +0x12, and Finalize clears the marker at +0x13. So an event
            -- needs at least 0x28 bytes, and the o stride of 16 put every
            -- event's mutex and condvar inside its neighbour's state. 0x40
            -- is the stride the earlier f port ran its waves with.
            light_event_stride = 0x40,
            light_event_auto_clear = 0x12,
            light_event_initialized = 0x13,
            light_event_state = 0x10,

            -- nn::account, for the per-user save survey. Captured from the
            -- live 1.0.1f SDK; each wrapper is 1.0.1o's in every instruction
            -- but its one `bl`, so each is held to this image's own encoding
            -- below rather than to the shared list.
            account_user_count = 0x199740,
            account_list_users = 0x1997d0,
        },
        signatures = {
            light_event_init = { "fd7bbda9f50b00f9f44f02a9fd030091f50300aa00700091f303022af403012a30861294a0820091" },
            light_event_wait = { "fd7bbda9f65701a9f44f02a9fd03009113700091f40300aae00313aaf18512948842403968010035964241f895820091884241f8df0208ebc1000054e00315aae10313aaeb8512948842403928ffff34884a40391f050071410000549f420039e00313aaf44f42a9f65741a9fd7bc3a8e4851214000000000000000000000000fd7bbea9f44f01a9fd03009113700091f40300aae00313aad2851294894a40393f05007188424039410000549f4200391f010071e00313aaf4079f1ad1851294e003142af44f41a9fd7bc2a8c0035fd6ff0301d1fd7b01a9f65702a9f44f03a9fd430091f30300aa810100b434e03bd50861009008c543f900810f91d98512948802008b0a00f092090500913f010aeb4825889a02000014e8031faa74720091e80700f9e00314aaae851294764241f8758200916842403968010035684241f8df0208eb01010054e2230091e00315aae10314aac7851294e0feff35f3031f2a" },
            light_event_signal = { "fd7bbda9f50b00f9f44f02a9fd03009113700091f40300aae00313aa2586129488424039480300352800805288420039884a4039a80000348082009135861294950640f910000014881640b908050031881600b983000054881a40b908050011881a00b9808200911e861294950640f905000014a00a40f9a16200d135861294b50640f9bf0214eb61ffff54e00313aaf44f42a9f50b40f9fd7bc3a80d861214fd7bbea9f44f01a9fd03009114700091f30300aae00314aafe8512947f420039e00314aaf44f41a9fd7bc2a801861214fd7bbda9f65701a9f44f02a9fd03009113700091f40300aae00313aaf18512948842403968010035964241f895820091884241f8df0208ebc1000054e00315aae10313aaeb851294" },
            light_event_finalize = { "1f4c0039c0035fd6" },
            light_event_clear = { "fd7bbea9f44f01a9fd03009114700091f30300aae00314aafe8512947f420039e00314aaf44f41a9fd7bc2a801861214fd7bbda9f65701a9" },
            -- The f account wrappers: 1.0.1o's bytes with this image's own
            -- `bl` targets, which the shared encodings must not admit.
            account_user_count = { "fd7bbea9f30b00f9fd030091f30300aad0db1094080040f9a1730091081140f900013fd680000034f30b40f9fd7bc2a8c0035fd6a81f40b9680200b9f30b40f9fd7bc2a8c0035fd6" },
            account_list_users = { "ff0303d1fd7b09a9f55300f9f44f0ba9fd430291f503022af40301aaf30300aaa8db1094e803009109018052a14300d1a8273fa9080040f9081940f900013fd6c0000034f44f4ba9f55340f9fd7b49a9ff030391c0035fd6e82740a9080109aabf7f3fa9880400b4e82741a9080109aac80200b4e82742a9080109aaa80200b4e82743a9080109aa880200b4e82744a9080109aa680200b4e82745a9080109aa480200b4e82746a9080109aa280200b4e82747a9080109aa1f0100f1e80080520805881a0c000014280080520a000014480080520800001468008052060000148800805204000014a800805202000014c8008052bf060071cb0400541f01156bea03152a09b1951abf06007161000054eb031faa15000014eb031faa4c797f928d420091ee030091af4300d11f2003d57f0109eb70050091d1410091d2318f9a1f0209eb6b09009130328f9a514a40a9ce810091b1493fa9114240a97f010cebb14182a861feff544a0100366aed7cd3ec0300917f0109eb8c010a8ba94300d18a020a8b8931899a2b2540a94b2500a9e0031f2a680200b9f44f4ba9f55340f9fd7b49a9ff030391c0035fd6" },
            -- Full live code windows; only this image accepts these encodings.
            frame_longjmp = { "135040a9155841a9176042a9196843a91b7044a91d7845a9023440f95f0000910824476d0a2c486d0c34496d0e3c4a6d3f00007120149f1ac0031fd6" },
            frame_load_table = { "a80240f90041348bf44f42a9f50b40f9fd7bc3a8c0035fd6" },
            frame_call4 = { "e00319aae10315aae20314aae30313aae7031faa083540f900013fd6f44f4ea9f6574da9f85f4ca9fa674ba9fd7b4aa9ffc30391c0035fd6" },
            frame_save_result = { "600200f9f30b40f9fd7bc2a8c0035fd6" },
            thread_create = { "ff8302d1fd7b04a9fb2b00f9fa6706a9f85f07a9f65708a9f44f09a9fd030191f40303aaf50302aaf70301aaf30300aa410400b4e81e40b9a80400341f050071a1060054e82240b9d90280521f05007148060054e82640b9091500513f7d0071c8050054890480523601084be81a40b9880300353b008052f80240f9fa0a40f9da0300b4d90280525f2f40f2610400541f0740f123040054082f4092e80300b501648152000180527a4a1294400b00b4f70300aa2a000014e0230091f7230091d4000094e81e40b9a8fbff357d37129438481294f603002ae81a40b9c8fcff341f05007181010054fb031f2af80240f9fa0a40f99afcffb5380200b4d90280521f0740f1a3000054082f4092c80100b402000014d9028052e003192af44f49a9f65748a9fb2b40f9f85f47a9fa6746a9fd7b44a9ff830291c0035fd6180088523800a0720107409100008252514a1294200600b4f70300aa1a044091e0820c91e1031f2aff22067902008152ff4a0c39ff620c390f2812941f2003d5a1050010ffea00f9e00317aae20317aae3031aaae40318aaff7e1ca9e503162a0d341294e0030035080a8052f5521ca9e8460c3928008052e8420c397b010037e00317aadc01009400010034f903002ae00317aaff420c39f3331294e00317aa7d2c1294ceffff17e00317aaf4420c9181030094ac020094e84e208be00317aa144100f9f8331294e80a40b2f9031f2a680200f9c2ffff1779018052c0ffff1779018052" },
            thread_join = { "fd7bbea9f44f01a9fd030091f40300aae803342a1f0940f221050054f30301aa1cffff971f0014eba100005460048052f44f41a9fd7bc2a8c0035fd680f27d924a00805208400c911f2003d51f2003d5097d5f083f050071c10000540a7d0b088bffff352a008052aa0000360e000014ea031f2a5f3f03d57f0100373f110071e1010054a90080521f2003d51f2003d50a7d5f085f110071a1010054097d0a088affff35e10313aafa020094e0031f2af44f41a9fd7bc2a8c0035fd6c0028052f44f41a9fd7bc2a8" },
            thread_exit = { "fd7bbea9f30b00f9fd030091f30300aa0437129468d03bd5a94c00d029810a9108f140f91f0100f1041149fac000005408054039090840b2081d00121f4101712001809ae803202a1f0940f28100005408f07d9209494c394900003591271294006107912100805213e900f9712b1294" },
            thread_try_wait = { "c86000f0e10300aa08c543f90081039134741214" },
            thread_sleep = { "38741214" },
            svc_get_service = { "fd7bbea9f44f01a9fd030091f30300aa020100b4280040395f0400f181050054ed031faaeb031faaea031faa05000014ed031faaeb031faaea031faae8031f2ae9031faaec031faaee031faaef031faa6b010daae803082a74d03bd56a010aaa490109aa280108aa290280d208010caa4900c0f208010eaa08010faa892200a9a86000b0005d45b9ac600094a0000034680200b9f44f41a9fd7bc2a8c0035fd6280280d22800c0f20800f0f2880200f908048052880a00b988824129680200b9f44f41a9fd7bc2a8c0035fd6290440395f0c00f129dd78d3030100542a0840395f0c00f14abd70d301010054ed031faaeb031faad4ffff17ed031faaeb031faaea031faad0ffff172b0c40395f1400f16c9d68d3e30000542b1040395f1400f16b7d60d3c1000054ed031faac7ffff17ed031faaeb031faac4ffff172d1440395f1c00f1ae5d58d3030100542d1840395f1c00f1ad3d50d3a0f7ff542f1c4039ef1d48d3bbffff17ed031faab8ffff17" },
            svc_send_sync = { "fd7bbfa9fd030091e80302aa027c409269d03bd53f0101eba0000054e00301aae10308aa4b65009403000014e00302aa466500940854001229c09e521f01096b68418b524800a0720801801a1f000071e003881a" },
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
        -- One SDK image has one byte sequence at thunk_ptr, but the port
        -- shipped two encodings for it. Both are kept HERE, per profile, so
        -- the guess cannot widen any other image's gate; narrowing this to
        -- the one that is really there needs the GC SDK image.
        signatures = {
            thunk_ptr = {
                "000c40f902078052080040f9040d40f90301805280001fd6",
                "000c40f9020b8052080040f9040d40f90301805280001fd6",
            },
        },
        expect = {
            present_head = "fd7bbea9f44f01a9fd030091081700d0",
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
        signatures = {
            thunk_ptr = {
                "000c40f902078052080040f9040d40f90301805280001fd6",
                "000c40f9020b8052080040f9040d40f90301805280001fd6",
            },
        },
        expect = {
            present_head = "fd7bbea9f44f01a9fd030091481600d0",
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

-- The accepted encodings for a key, or nil if nothing declares it.
--
-- A profile (or a resolved info table) may carry `signatures` to REPLACE the
-- shared list for its own image. That is how an image whose gadget was
-- compiled differently states what it really contains without widening the
-- gate every other image is held to: a guess about one title cannot weaken
-- the check on another.
---@param key string gadget key, e.g. "svc_send_sync"
---@param profile launcher.offsets.profile|launcher.resolve.image|nil carries `signatures`
---@return string[]? accepted encodings, nil when nothing declares the key
function M.signature(key, profile)
    local override = profile and profile.signatures and profile.signatures[key]
    if override then return override end
    return M.signatures[key]
end

-- True if `hex` is one of the accepted encodings for `key`.
---@param key string gadget key
---@param hex string hex of the code bytes read from the image
---@param profile launcher.offsets.profile|launcher.resolve.image|nil carries `signatures`
---@return boolean accepted
function M.accepts(key, hex, profile)
    for _, candidate in ipairs(M.signature(key, profile) or {}) do
        if candidate == hex then return true end
    end
    return false
end

-- Does the code at this image offset match what the profile declares?
--
-- This is the gate every per-image feature stands on, and it was written
-- six separate times before living here. One implementation means one
-- comparison length, one read, and one answer about which accepted
-- encoding matched - which matters for a key that has several.
--
-- `rva` defaults to the offset the profile names for the key, so the usual
-- call is verify(ffi, info, "svc_send_sync").
---@param ffi table
---@param info table resolved image: sdk_base plus off
---@param key string signature key
---@param rva integer? override the profile's offset
---@return boolean ok
---@return string? reason
---@return integer? which accepted encoding matched, 1-based
function M.verify(ffi, info, key, rva)
    if not (info and info.sdk_base and info.off) then
        return false, "unresolved image"
    end
    rva = rva or info.off[key]
    if not rva then
        return false, ("this image declares no %s offset"):format(key)
    end
    local accepted = M.signature(key, info)
    if not (accepted and accepted[1]) then
        return false, ("no signature declared for %s"):format(key)
    end
    -- One read of the longest accepted encoding, then prefix comparisons,
    -- so a key with several variants costs one read rather than several.
    local widest = 0
    for _, encoding in ipairs(accepted) do
        if #encoding > widest then widest = #encoding end
    end
    local actual = bytes.read_hex(ffi, info.sdk_base + rva, widest / 2)
    for index, encoding in ipairs(accepted) do
        if actual:sub(1, #encoding) == encoding then return true, nil, index end
    end
    return false, ("%s code at +%x differs from the profile's"):format(key, rva)
end

-- Verify several keys, stopping at the first that disagrees.
---@param ffi table
---@param info table
---@param keys string[]
---@return boolean ok
---@return string? reason
function M.verify_all(ffi, info, keys)
    for _, key in ipairs(keys) do
        local ok, why = M.verify(ffi, info, key)
        if not ok then return false, why end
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
-- running image; only the signature gates in resolve.lua establish that.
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
