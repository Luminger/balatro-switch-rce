-- Execute the packaged conf/main boot path with small host stubs. The prior
-- archive parsed but failed here because it indexed pcall(require)'s boolean.
local root = assert(arg[1], "pass the assembled .lovegame directory")
local app_boots, fs_boots, logs = 0, 0, {}
love = { filesystem = {
    append = function(_, msg) logs[#logs + 1] = msg; return true end,
} }
package.preload["bl.app"] = function()
    return { boot = function() app_boots = app_boots + 1 end }
end
package.preload["bl.fs_acquire"] = function()
    return { boot = function() fs_boots = fs_boots + 1 end }
end
dofile(root .. "/conf.lua")
dofile(root .. "/main.lua")
local ok, err = pcall(love.load)
assert(ok, "love.load failed: " .. tostring(err))
assert(app_boots == 2 and fs_boots == 1,
    ("expected conf+main app boot and one FS boot; got %d/%d"):format(app_boots, fs_boots))

-- A failed payload import must leave the existing launcher bootable.
package.loaded["bl.fs_acquire"] = nil
package.preload["bl.fs_acquire"] = function() error("deliberate import failure") end
local ok2, err2 = pcall(love.load)
assert(ok2, "payload import crashed launcher: " .. tostring(err2))
assert(app_boots == 3 and fs_boots == 1, "failed import unexpectedly ran FS boot")
assert(#logs > 0, "failed import was not logged")

-- Load the actual packaged FS module tree (under host LuaJIT) through the
-- real main.lua hook. No BL.fs.run() call or native SDK address is involved.
package.preload["bl.fs_acquire"] = nil
package.loaded["bl.fs_acquire"] = nil
package.loaded["bl.app"] = nil
package.path = root .. "/?.lua;" .. package.path
_G.__BL = nil
package.preload["bl.app"] = function()
    return { boot = function()
        _G.__BL = { state = "serving", tick = function() end,
                    log = { log = function() end } }
    end }
end
love.filesystem.read = function() return nil end
dofile(root .. "/main.lua")
local actualOk, actualErr = pcall(love.load)
assert(actualOk, "actual FS module import failed: " .. tostring(actualErr))
assert(_G.__BL and _G.__BL.fs and
       _G.__BL.fs.version == "balatro-fs-1.0",
       "actual packaged FS module was not registered")
assert(_G.__BL.fs.state == "idle", "boot unexpectedly started FS acquisition")
print("PASS: packaged conf/main boot, import isolation, actual FS module registration")
