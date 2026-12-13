-- love.* callback interception.
--
-- Two facts drive the design:
--
-- 1. We run BEFORE the app assigns its callbacks (conf.lua is loaded before
--    main.lua), so there is nothing to wrap yet. A metatable on the `love`
--    table catches the assignments when they happen - which is also what
--    makes this work unchanged whether the host is our standalone main.lua
--    or the game's.
-- 2. The stock love.threaderror, read out of this build's embedded
--    callbacks.lua, is:
--        function love.threaderror(t, err) error("Thread error ...", 0) end
--    i.e. it re-raises in the main state and kills the app. A worker bug
--    must not be able to do that, so ours logs instead.

local log = require("launcher.log")
local console = require("launcher.console")

-- A wrapper takes the callback the app assigned - nil when it has not
-- assigned one - and returns the function we rawset in its place.
---@alias launcher.hooks.wrapper fun(real: function?): function

-- What the launcher asks to have run from inside the intercepted
-- callbacks. Every entry is optional: install() is useful with none of
-- them, purely for the console toggle and the thread-error guard.
---@class launcher.hooks.handlers
---@field update? fun(dt: number) launcher work, before the app's own update
---@field status? fun(): string status bar text for the console
---@field frame_drawn? fun() the app's draw ran and did not raise
---@field focus? fun(focused: boolean)
---@field visible? fun(shown: boolean)
---@field quit? fun() the application really is exiting, not cancelling
---@field [string] function? focus/visible are also looked up by event name

---@class launcher.hooks
---@field installed table<string, boolean> callbacks whose love slot we own
---@field original table<string, function> the app's callback, before wrapping
---@field ours table<string, function> the wrapper we rawset, for identity checks
---@field wrappers table<string, launcher.hooks.wrapper>? nil until install ran
---@field thread_errors integer worker errors logged instead of re-raised
---@field app_update_dead boolean? the app's update raised and was disabled
---@field console_failed boolean? a console draw failure is already reported
local M = { installed = {}, original = {}, ours = {}, wrappers = nil,
            thread_errors = 0 }

---@param handlers launcher.hooks.handlers? defaults to no handlers at all
---@return launcher.hooks self
function M.install(handlers)
    handlers = handlers or {}
    ---@type table<string, launcher.hooks.wrapper>
    local wrappers = {}

    ---@param real function? the app's love.update
    ---@return function wrapped
    wrappers.update = function(real)
        ---@param dt number seconds since the previous frame
        ---@param ... any the rest of love.update's arguments, forwarded
        ---@return nil
        return function(dt, ...)
            if handlers.update then log.try("tick", handlers.update, dt) end
            if real and not M.app_update_dead then
                local ok, err = pcall(real, dt, ...)
                if not ok then
                    M.app_update_dead = true
                    log.error("APP", "app update disabled after: " .. tostring(err))
                end
            end
        end
    end

    ---@param real function? the app's love.draw
    ---@return function wrapped
    wrappers.draw = function(real)
        ---@param ... any love.draw's arguments, forwarded unchanged
        ---@return boolean drawn false when the frame was gated away
        return function(...)
            -- Self-healing works because update and draw heal each other:
            -- whichever hook survives re-wraps the one that was replaced.
            M.verify()
            ---@return string text empty when no status handler was supplied
            local status_ok, text = pcall(handlers.status or function() return "" end)
            local status = status_ok and text or "status unavailable"
            -- Frame gating: the console's content only changes on a clock
            -- tick, a log event or a status change. When nothing changed,
            -- skip the ENTIRE draw - including the clear in the shadowed
            -- main.lua - and return false so the custom love.run in
            -- main.lua also skips present(): an undrawn buffer must never
            -- be presented (that is what flickered). The front buffer
            -- simply keeps displaying the last presented frame, which the
            -- port's own error handler has always relied on at 10 fps.
            if console.visible and console.needs_frame
               and not console.needs_frame(status) then
                return false
            end
            if real and pcall(real, ...) and handlers.frame_drawn then
                pcall(handlers.frame_drawn)
            end
            if console.visible then
                local ok, err = pcall(console.draw, status)
                if ok then
                    M.console_failed = false  -- re-arm: report every failure
                elseif not M.console_failed then
                    M.console_failed = true
                    log.error("APP", "console draw: " .. tostring(err))
                end
            end
            return true
        end
    end

    ---@param real function? the app's love.keypressed
    ---@return function wrapped
    wrappers.keypressed = function(real)
        ---@param key string
        ---@param ... any scancode and isrepeat, forwarded unchanged
        ---@return any result whatever the app's handler returned
        return function(key, ...)
            if key == "f8" then console.visible = not console.visible; return end
            if real then return real(key, ...) end
        end
    end

    ---@param real function? the app's love.gamepadpressed
    ---@return function wrapped
    wrappers.gamepadpressed = function(real)
        ---@param js any the joystick the press came from
        ---@param button string
        ---@param ... any further arguments, forwarded unchanged
        ---@return any result whatever the app's handler returned
        return function(js, button, ...)
            if button == "back" then console.visible = not console.visible; return end
            if real then return real(js, button, ...) end
        end
    end

    for _,name in ipairs({"focus", "visible"}) do
        local event = name
        ---@param real function? the app's love.focus / love.visible
        ---@return function wrapped
        wrappers[event] = function(real)
            ---@param value boolean the new focus or visibility state
            ---@param ... any further arguments, forwarded unchanged
            ---@return any result whatever the app's handler returned
            return function(value, ...)
                if handlers[event] then log.try(event, handlers[event], value) end
                if real then return real(value, ...) end
            end
        end
    end

    ---@param real function? the app's love.quit
    ---@return function wrapped
    wrappers.quit = function(real)
        ---@param ... any love.quit's arguments, forwarded unchanged
        ---@return boolean? cancel true cancels the quit, as love.quit does
        return function(...)
            -- A true love.quit return cancels the quit. Only release the
            -- applet auto-sleep section if the application really exits.
            local cancel=real and real(...)
            if not cancel and handlers.quit then log.try("quit",handlers.quit) end
            return cancel
        end
    end

    ---@return function wrapped
    wrappers.threaderror = function()
        ---@param t any the thread that died
        ---@param err any the error it raised
        ---@return nil
        return function(t, err)
            M.thread_errors = M.thread_errors + 1
            log.phase("thread-error")
            log.error("APP", ("thread error (%s): %s"):format(tostring(t), tostring(err)))
        end
    end

    ---@return function wrapped
    wrappers.errhand = function()
        ---@param msg any the error LÖVE was about to report and exit on
        ---@return nil
        return function(msg)
            pcall(log.error, "APP", "FATAL " .. tostring(msg))
            pcall(log.error, "APP", tostring(debug.traceback("", 2)))
            console.visible = true
            ---@return nil
            pcall(function()
                while true do
                    if love.event then
                        pcall(love.event.pump)
                        for e in love.event.poll() do
                            if e == "quit" then return end
                        end
                    end
                    pcall(console.draw, "FATAL")
                    pcall(love.graphics.present)
                    if love.timer then pcall(love.timer.sleep, 0.1) end
                end
            end)
        end
    end

    M.wrappers = wrappers
    local love_t = rawget(_G, "love")
    local mt = getmetatable(love_t) or {}
    local prev = mt.__newindex
    ---@param t table the love table itself
    ---@param k string the key being assigned
    ---@param v any the value being assigned
    ---@return any result whatever an existing __newindex returned
    mt.__newindex = function(t, k, v)
        local wrap = wrappers[k]
        if wrap and type(v) == "function" then
            M.original[k] = v
            local ok, wrapped = pcall(wrap, v)
            rawset(t, k, ok and wrapped or v)
            if ok then
                M.ours[k] = wrapped
                M.installed[k] = true
            else
                -- The raw callback is installed so the title still runs,
                -- but this hook is NOT ours. Leaving it claimed made the
                -- failure permanent: verify() skips any key it does not
                -- own, so the hook was never recovered for the life of
                -- the process.
                M.ours[k], M.installed[k] = nil, false
                log.error("APP", ("wrapping love.%s failed: %s")
                    :format(tostring(k), tostring(wrapped)))
            end
            return
        end
        if prev then return prev(t, k, v) end
        rawset(t, k, v)
    end
    setmetatable(love_t, mt)

    -- Anything already assigned (different load order) is wrapped in place.
    for k, wrap in pairs(wrappers) do
        local cur = rawget(love_t, k)
        if cur and not M.installed[k] then
            M.original[k] = cur
            local ok, wrapped = pcall(wrap, cur)
            if ok then
                rawset(love_t, k, wrapped)
                M.ours[k] = wrapped
                M.installed[k] = true
            end
        end
    end
    -- These events can arrive before main.lua assigns any callbacks. Own
    -- them immediately; unlike update/draw there is no app implementation
    -- that we need to wait for.
    for _,name in ipairs({"focus","visible","quit"}) do
        if not M.installed[name] then
            local wrapped=wrappers[name](nil)
            rawset(love_t,name,wrapped)
            M.ours[name],M.installed[name]=wrapped,true
        end
    end
    return M
end

-- Lua's __newindex only fires for keys that are ABSENT. Once we have
-- rawset our wrapper, a later `love.update = f` overwrites it directly and
-- our hook is silently gone - so re-wrap anything that is no longer ours.
-- Cheap identity comparisons, called once per frame.
---@return nil
function M.verify()
    if not M.wrappers then return end
    local love_t = rawget(_G, "love")
    for k, wrap in pairs(M.wrappers) do
        local cur = rawget(love_t, k)
        -- Re-wrap both when something replaced our wrapper and when we
        -- never managed to install one: a wrap that failed earlier leaves
        -- the raw callback in place, and an unowned key is exactly the
        -- case that needs retrying rather than skipping.
        if type(cur) == "function" and cur ~= M.ours[k] then
            M.original[k] = cur
            local ok, wrapped = pcall(wrap, cur)
            if ok then
                rawset(love_t, k, wrapped)
                M.ours[k] = wrapped
                log.info("APP", "re-wrapped love." .. k .. " (it had been replaced)")
            end
        end
    end
end

return M
