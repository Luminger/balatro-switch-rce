-- require() of a module that does not exist must be an error, not the end
-- of the title.
--
-- Lua's own file loaders search package.path and package.cpath through libc:
-- "./?.lua", "/usr/local/share/lua/5.1/?.lua", "./?.so" and so on. None of
-- those names a mount on this platform. Opening one merely fails on most
-- supported SDKs, but on Gravity Circuit's it aborts the title (nn::fs,
-- invalid mount name). So `pcall(require, "something.optional")`, harmless
-- on one title, kills another.
--
-- Nothing is ever found through those searches here. Modules come from
-- package.preload and from LÖVE's loaders, which read through
-- love.filesystem. So the libc searches are emptied, and a missing module
-- is the ordinary "module not found" error on every title.
--
-- This runs only in a state the launcher owns. A game started through the
-- boot passthrough never sees it.
local M = {}

---@param target table the `package` table of this Lua state
---@return table target
function M.install(target)
    target.path, target.cpath = "", ""
    return target
end

return M
