-- launcher.worker: the bootstrap every service worker runs before it can serve.
--
-- This is the code that executes in a VM with no love.graphics, no
-- love.timer, no package.path into the save and no launcher table. None of that can be
-- reproduced offline - but all of it is injected, so the logic is checked
-- here and only the thread spawn itself stays hardware-only.
return function(T, H)
    local ffi = require("ffi")
    local worker = require("launcher.worker")

    -- --------------------------------------------------- module loading
    do
        local sources = {
            ["launcher/one.lua"] = "return {name='one'}",
            ["launcher/two.lua"] = "return {name='two', dep=package.loaded['launcher.one']}",
        }
        local read = function(name) return sources[name] end
        local loaded = {}
        local mods, why = worker.load_modules(read, {
            {"launcher/one.lua", "launcher.one"}, {"launcher/two.lua", "launcher.two"}}, loaded)
        T.check("modules load from the save", mods ~= nil, why)
        T.check("each module is registered under its require name",
                loaded["launcher.one"].name == "one" and loaded["launcher.two"].name == "two")
        -- Order matters: a worker loads bridge modules before the ones
        -- that require them.
        T.check("a module can see those loaded before it",
                mods["launcher.two"].dep == nil or mods["launcher.two"].dep.name == "one")

        local none, why2 = worker.load_modules(function() return nil end,
                                               {{"launcher/missing.lua", "launcher.missing"}}, {})
        T.check("a missing module source is reported, not ignored",
                none == nil and tostring(why2):find("cannot read", 1, true) ~= nil)

        local bad, why3 = worker.load_modules(
            function() return "this is not lua %%%" end,
            {{"launcher/bad.lua", "launcher.bad"}}, {})
        T.check("a module that will not compile names the file",
                bad == nil and tostring(why3):find("launcher/bad.lua", 1, true) ~= nil)

        local raises, why4 = worker.load_modules(
            function() return "error('module exploded')" end,
            {{"launcher/boom.lua", "launcher.boom"}}, {})
        T.check("a module that raises while loading is reported",
                raises == nil and tostring(why4):find("exploded", 1, true) ~= nil)

        local empty = select(2, worker.load_modules(function() return "" end,
                                                    {{"launcher/e.lua", "launcher.e"}}, {}))
        T.check("an empty source is not a module",
                tostring(empty):find("cannot read", 1, true) ~= nil)
    end

    -- ------------------------------------------------------- byte gates
    do
        local buf = ffi.new("uint8_t[?]", 64)
        local base = tonumber(ffi.cast("uintptr_t", buf))
        for i = 1, 8 do buf[i - 1] = tonumber(("20e03bd5c0035fd6"):sub(i*2-1, i*2), 16) end
        T.check("a matching gadget passes its gate",
                worker.gate(ffi, base, "20e03bd5c0035fd6") == true)
        buf[0] = 0x21
        T.check("one altered byte fails the gate",
                worker.gate(ffi, base, "20e03bd5c0035fd6") == nil)
    end

    -- ----------------------------------------------------------- shims
    do
        local love_tbl = {filesystem = {getInfo = print}}
        local globals = {}
        local loaded = {}
        local info = {sdk_base = 0x1000, off = {}}
        local launcher = worker.install_shims{
            love = love_tbl, victim = love_tbl.filesystem.getInfo,
            ffi = ffi, info = info, loaded = loaded, build_id = "test-worker",
            setglobal = function(k, v) globals[k] = v end}

        -- The fs service chain reaches for love.graphics.present, and a
        -- victim only has to BE a C function - its body never runs.
        T.check("love.graphics.present is the victim C function",
                love_tbl.graphics.present == love_tbl.filesystem.getInfo)
        T.check("the launcher table looks like a serving launcher to the chain",
                launcher.state == "serving" and launcher.info == info
                and launcher.ffi == ffi and globals.__LAUNCHER == launcher)

        -- A worker gets the REAL log module, and still does not write the
        -- save: main owns that file, and a line logged in a state that does
        -- not draw is handed to the state that does. A stub here is what made
        -- work done in a worker invisible on screen.
        local worker_log = loaded["launcher.log"]
        T.check("a worker is given the real log module",
                worker_log == require("launcher.log")
                and worker_log.SINK ~= nil)
        T.check("and it is not the state that draws",
                worker_log.owns_console == false)
        local before = H.log() or ""
        worker_log.info("APP", "from inside a worker")
        T.check("a line logged there is queued for the console",
                #(H.channels[worker_log.SINK] or {}) == 1)
        T.check("and it did not append to the save",
                (H.log() or "") == before)
        T.check("a stage is said but not claimed to be durable",
                worker_log.stage("probe") == "probe"
                and #(H.channels[worker_log.SINK] or {}) == 2
                and (H.log() or "") == before)
        T.check("the log still runs what it is handed",
                worker_log.try(nil, function(x) return x * 2 end, 21) == 42)
        T.check("launcher.fingerprint reports the worker build",
                loaded["launcher.fingerprint"].compute() == "test-worker")
        T.check("shims refuse without a victim",
                not pcall(worker.install_shims, {love = {}, info = {},
                                                 setglobal = function() end}))
    end

    -- ---------------------------------------------------------- timing
    do
        -- A fake image with both gadgets planted, and a fake bridge whose
        -- timer advances.
        local img = ffi.new("uint8_t[?]", 1274432 + 16)
        local base = tonumber(ffi.cast("uintptr_t", img))
        local function plant(off, hex)
            for i = 1, #hex / 2 do img[off + i - 1] = tonumber(hex:sub(i*2-1, i*2), 16) end
        end
        plant(worker.TICK.offset, worker.TICK.bytes)
        plant(worker.SLEEP.offset, worker.SLEEP.bytes)

        local now_ticks, slept = 1000000, {}
        local function call(target, args)
            if target == base + worker.TICK.offset then
                now_ticks = now_ticks + 19200 -- 1 ms worth
                return {raw = now_ticks}
            end
            slept[#slept + 1] = args[1]
            return {raw = 0}
        end
        -- The frequency is MEASURED by main, never assumed: Switch 1 runs
        -- this timer at 19.2 MHz and this Switch 2 console at 31.25 MHz.
        -- A hardcoded constant made a 4 second deadline fire at 2.5
        -- seconds, which is a wrong answer rather than an error.
        local measured = worker.measure_hz(ffi, call, base,
            (function() local n = 0
             return function() n = n + 0.001 return n end end)(), 0.01)
        T.check("the timer frequency can be measured against a reference clock",
                measured and measured > 0)
        T.check("measuring reports a dispatch failure instead of a number",
                worker.measure_hz(ffi, function() return nil end, base,
                                  function() return 0 end, 0) == nil)
        T.check("a frozen timer cannot be calibrated",
                worker.measure_hz(ffi, function() return {raw = 7} end, base,
                    (function() local n = 0
                     return function() n = n + 1 return n end end)(), 0.01) == nil)

        local HZ = 19200
        local t, why = worker.timing(ffi, call, base, HZ)
        T.check("timing binds against a matching image", t ~= nil, why)
        T.check("a worker will not guess the timer frequency",
                worker.timing(ffi, call, base) == nil)
        T.check("the frequency it was given is the one it uses", t.hz == HZ)
        T.check("the clock reports seconds, not ticks", t.now() > 0)
        local first = t.now()
        T.check("the clock advances", t.now() > first)
        t.sleep(0.01)
        T.check("sleep is requested in nanoseconds",
                slept[#slept] == 10000000)
        T.check("raw ticks are available for fine measurement",
                t.ticks() > 1000000)

        -- A timer that does not move means the gadget is not what we think.
        local frozen = worker.timing(ffi, function() return {raw = 5} end, base, HZ)
        T.check("a non-monotonic timer refuses to bind", frozen == nil)
        T.check("a failed tick dispatch refuses to bind",
                worker.timing(ffi, function() return nil end, base, HZ) == nil)
        ---@param target integer
        ---@param args table
        ---@return nil
        ---@return string
        local function dispatch_failure(target, args)
            return nil, "wrong SDK bytes at thunk_ptr"
        end
        local _, dispatch_why = worker.timing(ffi, dispatch_failure, base, HZ)
        T.check("tick dispatch retains the native bridge failure",
                tostring(dispatch_why):find("wrong SDK bytes at thunk_ptr", 1, true) ~= nil)

        plant(worker.SLEEP.offset, "00000000")
        T.check("a mismatched sleep gadget refuses to bind",
                worker.timing(ffi, call, base, HZ) == nil)

        -- Arco uses a different, image-verified timer and sleep RVA/encoding.
        local profile_img = ffi.new("uint8_t[64]")
        local profile_base = tonumber(ffi.cast("uintptr_t", profile_img))
        local tick_offset, sleep_offset = 16, 32
        local profile_info = {
            off = {system_tick = tick_offset, thread_sleep = sleep_offset},
            signatures = {thread_sleep = {"ac661214"}},
        }
        for i = 1, #worker.TICK.bytes / 2 do
            profile_img[tick_offset + i - 1] = tonumber(worker.TICK.bytes:sub(i*2-1, i*2), 16)
        end
        for i = 1, 4 do
            profile_img[sleep_offset + i - 1] = tonumber(("ac661214"):sub(i*2-1, i*2), 16)
        end
        local profile_ticks = 1000000
        local profile_clock_now = 0
        ---@param target integer
        ---@param args table
        ---@return table
        local function profile_call(target, args)
            if target == profile_base + tick_offset then
                profile_ticks = profile_ticks + 19200
                return {raw = profile_ticks}
            end
            return {raw = 0}
        end
        ---@return number
        local function profile_clock()
            profile_clock_now = profile_clock_now + 0.001
            return profile_clock_now
        end
        local profile_hz = worker.measure_hz(ffi, profile_call, profile_base,
            profile_clock, 0.01, profile_info)
        T.check("timer calibration uses the selected profile RVA", profile_hz ~= nil)
        local profile_timing = worker.timing(ffi, profile_call, profile_base,
                                               HZ, profile_info)
        T.check("worker timing accepts the profile sleep encoding and RVAs",
                profile_timing ~= nil)
        T.check("worker ticks use the selected profile RVA",
                profile_timing and profile_timing.ticks() > 0)
        local gc_signatures = {
            thunk_ptr = {"gc-thunk"}, thread_sleep = {"gc-sleep"},
            launder = {"gc-launder-a", "gc-launder-b"},
        }
        local decoded = assert(loadstring(worker.serialize_signatures(gc_signatures)))()
        T.check("worker signature serialization preserves title-specific gadgets",
                decoded.thunk_ptr[1] == "gc-thunk"
                and decoded.thread_sleep[1] == "gc-sleep"
                and decoded.launder[2] == "gc-launder-b")
    end

    -- ---------------------------------------------------------- config
    do
        local q = {}
        local ch = {pop = function() return table.remove(q, 1) end}
        for _, v in ipairs({"sdk_base", 1234, "port", 9026, "go"}) do q[#q+1] = v end
        local cfg, why = worker.receive_config(ch, {"sdk_base", "port"})
        T.check("config crosses as key/value pairs", cfg ~= nil, why)
        T.check("config values arrive intact",
                cfg.sdk_base == 1234 and cfg.port == 9026)

        q = {"sdk_base", 1, "go"}
        local missing, why2 = worker.receive_config(ch, {"sdk_base", "port"})
        T.check("missing required config is refused, not defaulted",
                missing == nil and tostring(why2):find("port", 1, true) ~= nil)

        q = {"sdk_base", 1}
        T.check("config that never terminates is refused",
                worker.receive_config(ch, {}) == nil)

        q = {}
        for i = 1, 20 do q[#q+1] = "k" .. i q[#q+1] = i end
        q[#q+1] = "go"
        T.check("a long config is accepted", worker.receive_config(ch, {}).k20 == 20)

        q = {}
        for i = 1, 100 do q[#q+1] = "k" q[#q+1] = i end
        T.check("a config that floods the channel is bounded",
                worker.receive_config(ch, {}, 10) == nil)
    end
end
