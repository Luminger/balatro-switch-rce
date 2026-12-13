-- launcher.setup: what every Lua state the launcher owns is given, once.
--
-- The clock functions and the module search have their own tests
-- (timekeeping, stdrequire). This one covers that setup applies all of them
-- together, and the third thing it does: a state cannot quit the title from
-- Lua, because on hardware that has always ended in a crash.
---@param T table|{check: fun(string, any, any?): nil}
---@param H table
---@return nil
return function(T, H)
    local check = T.check
    local setup = require("launcher.setup")

    -- A stand-in state: its own package, os and love tables.
    ---@return table state, table pushed
    local function state()
        local pushed = {}
        return {
            package = {path = "./?.lua", cpath = "./?.so", preload = {}},
            os = {time = os.time, date = os.date, clock = os.clock},
            love = {event = {
                ---@return nil
                quit = function() pushed[#pushed + 1] = "quit()" end,
                ---@param name string
                ---@return string name
                push = function(name) pushed[#pushed + 1] = name; return name end,
                ---@return nil
                pump = function() end}},
        }, pushed
    end

    local main, pushed = state()
    H.clock = 10
    local log = require("launcher.log")
    log.claim_console()
    setup.install(main.package, main.os, main.love, log)
    check("a missing module is an error in a state that was set up",
          main.package.path == "" and main.package.cpath == "")
    H.clock = 12.5
    check("the clock functions answer from the launcher's clock",
          main.os.clock() == 2.5 and main.os.time() == 2)

    check("love.event.quit is gone", main.love.event.quit == nil)
    local ok, why = pcall(main.love.event.push, "quit")
    check("a quit event cannot be pushed from Lua, and the error says what to do",
          not ok and tostring(why):find("close it from the HOME menu", 1, true) ~= nil
          and #pushed == 0, tostring(why))
    check("every other event still goes through",
          main.love.event.push("focus") == "focus" and pushed[1] == "focus")
    check("what the launcher itself uses of love.event is untouched",
          type(main.love.event.pump) == "function")

    -- Setting a state up twice changes nothing more: one wrapper, not two.
    local wrapped = main.love.event.push
    setup.install(main.package, main.os, main.love, log)
    check("a second setup does not wrap again", main.love.event.push == wrapped)

    -- A worker has not loaded love.event. If it ever does, it gets it
    -- without quit, through the opener LÖVE registered.
    local worker = state()
    local event = worker.love.event
    worker.love.event = nil
    ---@return table module
    worker.package.preload["love.event"] = function()
        worker.love.event = event
        return event
    end
    setup.install(worker.package, worker.os, worker.love, nil)
    check("a state with no clock keeps its own clock functions",
          worker.os.time == os.time and worker.os.clock == os.clock)
    local opened = worker.package.preload["love.event"]()
    check("love.event loaded later arrives without quit",
          opened == event and event.quit == nil and not pcall(event.push, "quit"))

    -- A state with no love table at all is still set up.
    local bare = {package = {path = "x", cpath = "y"}, os = {}}
    setup.install(bare.package, bare.os, nil, nil)
    check("a state without love is set up as far as it goes", bare.package.path == "")

    -- The two places it runs.
    H.install(); H.reset_modules()
    local channel = love.thread.getChannel("setup_ctl")
    channel:push("go")
    require("launcher.worker").receive_config(channel)
    check("every worker sets its state up when it takes its config",
          package.path == "" and love.event.quit == nil
          and not pcall(love.event.push, "quit"))
    local main_source = assert(io.open("src/lua/main.lua")):read("*a")
    check("nothing in the launcher's entry point quits",
          not main_source:find("event.quit", 1, true))
end
