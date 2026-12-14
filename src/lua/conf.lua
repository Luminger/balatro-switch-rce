-- The game's own conf.lua, run from the save.
--
-- love.filesystem resolves the save ahead of the game, so where a title
-- looks in the save for conf.lua, this file is what it finds. It adds
-- nothing of its own: it reads the game's conf.lua from where the game
-- shipped it and runs that. Every title therefore starts with the
-- configuration its game wrote, whether or not it found this file first -
-- some never do, because they read conf.lua before their save is mounted -
-- and whether the launcher or the game is about to run.
--
-- The launcher does NOT start here. It starts from main.lua, which is the
-- one file every supported title finds in the save, and which first decides
-- whether the game is wanted instead (launcher.passthrough). A launcher
-- that had already hooked the love table from here would be something the
-- game inherits.
--
-- WHY THE FILE EXISTS AT ALL. Earlier builds shipped a conf.lua that booted
-- the launcher, and an update writes over files without deleting any. This
-- one has to be there to replace that one.
--
-- Nothing below may raise: an error in conf.lua happens before
-- love.errhand exists, so it is an unrecoverable boot failure.
---@return nil
pcall(function()
    local ok, why = pcall(function()
        local passthrough = require("launcher.passthrough")
        local conf, reason = passthrough.game_chunk(love, io, "conf.lua")
        if not conf then error(reason, 0) end
        -- As LÖVE would have run it: a module named "conf".
        conf("conf")
    end)
    if not ok then
        love.filesystem.append("launcher_log.txt",
            "[conf] the game's conf.lua did not run: " .. tostring(why) .. "\n")
    end
end)
