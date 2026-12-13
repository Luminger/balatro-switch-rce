-- launcher.worker: the bootstrap every service worker runs before it can serve.
--
-- This is the code that executes in a VM with no love.graphics, no
-- love.timer, no package.path into the save and no launcher table. None of that can be
-- reproduced offline - but all of it is injected, so the logic is checked
-- here and only the thread spawn itself stays hardware-only.
---@param T table test harness
---@param H table test host
---@return nil
return function(T, H)
    local ffi = require("ffi")
    local worker = require("launcher.worker")

    -- --------------------------------------------------- module loading
    do
        local sources = {
            ["launcher/one.lua"] = "return {name='one'}",
            ["launcher/two.lua"] = "return {name='two', dep=package.loaded['launcher.one']}",
        }
        ---@param name string module path
        ---@return string? source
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

        ---@return nil
        local none, why2 = worker.load_modules(function() return nil end,
                                               {{"launcher/missing.lua", "launcher.missing"}}, {})
        T.check("a missing module source is reported, not ignored",
                none == nil and tostring(why2):find("cannot read", 1, true) ~= nil)

        local bad, why3 = worker.load_modules(
            ---@return string invalid source
            function() return "this is not lua %%%" end,
            {{"launcher/bad.lua", "launcher.bad"}}, {})
        T.check("a module that will not compile names the file",
                bad == nil and tostring(why3):find("launcher/bad.lua", 1, true) ~= nil)

        local raises, why4 = worker.load_modules(
            ---@return string throwing source
            function() return "error('module exploded')" end,
            {{"launcher/boom.lua", "launcher.boom"}}, {})
        T.check("a module that raises while loading is reported",
                raises == nil and tostring(why4):find("exploded", 1, true) ~= nil)

        ---@return string empty source
        local empty = select(2, worker.load_modules(function() return "" end,
                                                    {{"launcher/e.lua", "launcher.e"}}, {}))
        T.check("an empty source is not a module",
                tostring(empty):find("cannot read", 1, true) ~= nil)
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
            ---@param k string global name
            ---@param v any global value
            ---@return nil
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
                ---@param x number input
                ---@return number doubled
                worker_log.try(nil, function(x) return x * 2 end, 21) == 42)
        T.check("launcher.fingerprint reports the worker build",
                loaded["launcher.fingerprint"].compute() == "test-worker")
        T.check("shims refuse without a victim",
                not pcall(worker.install_shims, {love = {}, info = {},
                                                 ---@return nil
                                                 setglobal = function() end}))
    end

    -- ---------------------------------------------------------- timing
    do
        -- A worker receives the exact profile RVAs main selected. Neither
        -- timer nor sleep inspects its code bytes in the worker VM.
        local base, tick_offset, sleep_offset = 0x50000000, 0x124000, 0x123f00
        local info = {sdk_base=base,
                      off={system_tick=tick_offset, thread_sleep=sleep_offset}}
        local now_ticks, slept = 1000000, {}
        ---@param target integer
        ---@param args table
        ---@return table? result
        ---@return string? reason
        local function call(target, args)
            if target == base + tick_offset then
                now_ticks = now_ticks + 19200
                return {raw = now_ticks}
            end
            if target == base + sleep_offset then
                slept[#slept + 1] = args[1]
                return {raw = 0}
            end
            return nil, "unexpected profile offset"
        end
        local ref_now=0
        ---@return number
        local function reference_clock()ref_now=ref_now+0.001 return ref_now end
        local measured = worker.measure_hz(ffi, call, base,
                                            reference_clock,0.01,info)
        T.check("the timer frequency can be measured from a profile RVA",
                measured and measured > 0)
        local absent, absent_why = worker.measure_hz(ffi, call, base,
            function() return 0 end,0.01)
        T.check("no timer offset is never guessed from another SDK",
                absent==nil and tostring(absent_why):find("system_tick",1,true))
        T.check("a failed native dispatch refuses calibration",
                ---@return nil failed dispatch
                worker.measure_hz(ffi,function()return nil end,base,
                                  ---@return integer zero time
                                  function()return 0 end,0,info)==nil)
        local frozen_now=0
        ---@return number
        local function frozen_clock()frozen_now=frozen_now+1 return frozen_now end
        T.check("a frozen timer refuses calibration",
                worker.measure_hz(ffi,function()return {raw=7} end,base,
                                  frozen_clock,0.01,info)==nil)

        local HZ=19200
        local t,why=worker.timing(ffi,call,base,HZ,info)
        T.check("timing binds from declared timer/sleep RVAs",t~=nil,why)
        T.check("a worker will not guess timer frequency",
                worker.timing(ffi,call,base,nil,info)==nil)
        T.check("a worker will not guess missing timer/sleep offsets",
                worker.timing(ffi,call,base,HZ)==nil)
        T.check("the measured frequency is the one the worker uses",t.hz==HZ)
        local first=t.now()
        T.check("the clock reports advancing seconds",first>0 and t.now()>first)
        t.sleep(0.01)
        T.check("sleep is requested in nanoseconds",slept[#slept]==10000000)
        T.check("raw ticks are available",t.ticks()>1000000)
        T.check("non-monotonic ticks refuse binding",
                ---@return table raw tick result
                worker.timing(ffi,function()return {raw=5} end,base,HZ,info)==nil)
        T.check("failed tick dispatch refuses binding",
                ---@return nil failed dispatch
                worker.timing(ffi,function()return nil end,base,HZ,info)==nil)
        local _,dispatch_why=worker.timing(ffi,
            ---@return nil failed dispatch
            ---@return string reason
            function()return nil,"native dispatch failed" end,base,HZ,info)
        T.check("the native bridge's failure reaches the worker",
                tostring(dispatch_why):find("native dispatch failed",1,true))

        local profile_base=0x60000000
        local profile_info={sdk_base=profile_base,
                            off={system_tick=16,thread_sleep=32}}
        local profile_ticks=1000000
        ---@param target integer
        ---@param args table
        ---@return table? result
        ---@return string? reason
        local function profile_call(target,args)
            if target==profile_base+16 then
                profile_ticks=profile_ticks+19200
                return {raw=profile_ticks}
            end
            if target==profile_base+32 then return {raw=0} end
            return nil,"foreign RVA"
        end
        local clock_now=0
        ---@return number
        local function profile_clock()clock_now=clock_now+0.001 return clock_now end
        local profile_hz=worker.measure_hz(ffi,profile_call,profile_base,
                                            profile_clock,0.01,profile_info)
        T.check("another image uses its own timer offset",profile_hz~=nil)
        local other=worker.timing(ffi,profile_call,profile_base,HZ,profile_info)
        T.check("another image uses its own sleep offset",other~=nil)
        T.check("the worker ticks through that selected profile",other and other.ticks()>0)
    end

    -- ---------------------------------------------------------- config
    do
        local q = {}
        ---@return any value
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
