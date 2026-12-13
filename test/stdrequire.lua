-- A module that does not exist must be an ordinary error on every title.
--
-- What is tested here is the launcher's side: the libc module searches are
-- emptied in every state it owns, and nothing that actually finds modules is
-- touched. That opening those paths aborts Gravity Circuit is a fact about
-- that title's SDK; the emulator gate asks each real image for a missing
-- module and requires an error back.
---@param T table|{check: fun(string, any, any?): nil}
---@param H table
---@return nil
return function(T, H)
    local check = T.check
    local stdrequire = require("launcher.stdrequire")

    -- A stand-in for a console state's `package` table.
    local loaders, preload = {}, {}
    local target = {path = "./?.lua;/usr/local/share/lua/5.1/?.lua",
                    cpath = "./?.so;/usr/local/lib/lua/5.1/?.so",
                    loaders = loaders, preload = preload}
    check("both libc search paths are emptied",
          stdrequire.install(target) == target and target.path == "" and target.cpath == "")
    check("the loaders and the preload table are left alone",
          target.loaders == loaders and target.preload == preload)

    -- On this interpreter's real package table: what finds modules still does.
    ---@return table module
    package.preload["stdrequire.probe"] = function() return {here = true} end
    stdrequire.install(package)
    check("a preloaded module is still found", require("stdrequire.probe").here == true)
    package.loaded["launcher.bytes"] = nil
    check("a launcher module is still found, through the loader that reads the save",
          type(require("launcher.bytes")) == "table")
    local ok, why = pcall(require, "no.such.module")
    check("a missing module is an error that says so",
          not ok and tostring(why):find("module 'no.such.module' not found", 1, true) ~= nil,
          tostring(why))
    check("and no libc path was tried for it",
          not tostring(why):find("/usr/local", 1, true)
          and not tostring(why):find("no file", 1, true), tostring(why))
    package.preload["stdrequire.probe"], package.loaded["stdrequire.probe"] = nil, nil

    -- Every worker does the same when it takes its config, whatever it is for.
    H.install(); H.reset_modules()
    check("the harness restored this interpreter's own search paths",
          package.path ~= "" and package.cpath ~= "")
    local channel = love.thread.getChannel("stdrequire_ctl")
    channel:push("port"); channel:push(1); channel:push("go")
    local cfg = require("launcher.worker").receive_config(channel, {"port"})
    check("a worker empties them before any of its own code runs",
          cfg ~= nil and package.path == "" and package.cpath == "")

    -- And main does it at boot, in the same breath as the clock.
    local source = assert(io.open("src/lua/launcher/app.lua")):read("*a")
    check("the launcher sets its state up when it boots",
          source:find('require("launcher.setup").install(package,os,love,log)', 1, true) ~= nil)
end
