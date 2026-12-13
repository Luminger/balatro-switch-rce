-- One setup for every Lua state the launcher owns.
--
-- A stock state has a few things in it that differ from title to title, or
-- that end the title when touched. Main runs this when it boots, and every
-- worker runs it when it takes its config, before any of its own code. So
-- no state the launcher owns is left with them:
--
--   * require() of a missing module is an error, not an abort
--     (launcher.stdrequire);
--   * os.time, os.date and os.clock answer from the launcher's clock, in a
--     state that has one (launcher.stdtime);
--   * love.event.quit is gone, and a quit event cannot be pushed.
--
-- A game started through the boot passthrough never sees any of it.
local M = {}

-- love.event.quit() has always ended the title in a crash on hardware: an
-- instruction abort at address zero while LÖVE tears down, and the system's
-- "the software was closed because an error occurred" dialog. Nothing in
-- the launcher needs it; the title is closed from the HOME menu, and a quit
-- the system asks for does not come through here. Leaving the function in
-- place only invites whoever is at the other end of the RPC to call it.
M.QUIT_REFUSED = "quitting from Lua crashes this title; close it from the HOME menu"

-- Event tables already handled, so a second setup does not wrap twice.
---@type table<table, boolean>
local handled = setmetatable({}, { __mode = "k" })

---@param event any a state's love.event table, if it has one
---@return nil
local function without_quit(event)
    if type(event) ~= "table" or handled[event] then return end
    handled[event] = true
    event.quit = nil
    local push = event.push
    if type(push) ~= "function" then return end
    ---@param name any the event name
    ---@param ... any its arguments
    ---@return any
    function event.push(name, ...)
        if name == "quit" then error(M.QUIT_REFUSED, 2) end
        return push(name, ...)
    end
end

---@param package_table table the state's `package` table
---@param os_table table the state's `os` table
---@param love_table table? the state's `love` table
---@param log launcher.log? the launcher's clock, when this state has adopted one
---@return nil
function M.install(package_table, os_table, love_table, log)
    require("launcher.stdrequire").install(package_table)
    if log then
        require("launcher.stdtime").install(os_table, log)
    end
    if type(love_table) ~= "table" then return end
    without_quit(love_table.event)
    -- A state that has not loaded love.event yet gets it without quit when
    -- it does: LÖVE registers each module's opener in package.preload.
    local preload = package_table.preload
    local open = type(preload) == "table" and preload["love.event"]
    if love_table.event == nil and type(open) == "function" then
        ---@param ... any what require passes an opener
        ---@return any module
        preload["love.event"] = function(...)
            local module = open(...)
            without_quit(module)
            without_quit(love_table.event)
            return module
        end
    end
end

return M
