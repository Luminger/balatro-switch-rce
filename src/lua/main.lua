-- Savedata copy of the cart's main.lua, which SHADOWS it - so Balatro never
-- runs: no require of game/globals, no G, no asset load, no sound/save
-- manager threads. What remains is LÖVE 11.4 + LuaJIT + ffi on the console,
-- booting in about a second.
--
-- Still the same process and NPDM: same granted services, savedata-only
-- filesystem, no SD on retail. A Lua shell inside that sandbox, not an
-- escape.
--
-- RECOVERY: the shadow wins, so a broken file here can make the title
-- unbootable. The cart ROM is untouched; restore a known-good JKSV backup
-- or remove this shadow from a separate save manager. Once the launcher has
-- started its FTP listener, modules can instead be replaced in-place.
-- Everything here is pcall'd.

-- Some titles' romfs conf.lua runs before save data is mounted, so their
-- `t.window = false` cannot be shadowed by our savedata conf.lua and LÖVE
-- never opens a window. The condition is "no window by the time we boot",
-- not any particular title: if one is already open (our conf.lua ran and
-- requested 0x0) leave it; otherwise open one at the console's native
-- resolution. This keys on the actual window state, never on the title.
if arg == nil then arg = {} end

---@return nil
local function ensure_window()
    local window = love.window
    if not window then
        pcall(love.filesystem.append, "launcher_log.txt", "[main] no love.window API\n")
        return
    end
    local open_ok, is_open = pcall(window.isOpen)
    if open_ok and is_open then return end

    local mode_ok, result = pcall(window.setMode, 0, 0, {resizable = false})
    if not mode_ok or result == false then
        pcall(love.filesystem.append, "launcher_log.txt",
              "[main] window setup failed: " .. tostring(result) .. "\n")
        return
    end
    pcall(window.setTitle, "LOVE 2D Switch RCE")
end

-- love.run below calls this with the parsed argv; it is forwarded to the
-- game's own love.load when a passthrough chord is held, and otherwise
-- unused.
---@param args table? the parsed command-line arguments
---@return nil
function love.load(args)
    ensure_window()
    -- Hold a configured chord (ZL or ZR by default) to play the game
    -- instead of the launcher. If the game cannot be started, carry on and
    -- boot the launcher as usual.
    local ok_pt, passthrough = pcall(require, "launcher.passthrough")
    if ok_pt and love.joystick and love.joystick.getJoysticks then
        local held = pcall(love.joystick.getJoysticks) and passthrough.held(love.joystick.getJoysticks())
        if held then
            local ran, why = passthrough.run_game(love, args)
            if ran then return end
            pcall(love.filesystem.append, "launcher_log.txt",
                  "[main] game passthrough requested but the game would not start: "
                  .. tostring(why) .. "; booting the launcher\n")
        end
    end
    -- conf.lua normally booted the launcher already; reuse it if so.
    local ok, mod = pcall(require, "launcher.app")
    if ok then
        mod.boot()
    else
        pcall(love.filesystem.append, "launcher_log.txt", "[main] require launcher.app: " .. tostring(mod) .. "\n")
    end
end

-- Custom run loop. The stock LÖVE loop clears, draws and presents every
-- frame; ours only enters the graphics block when the console actually
-- needs one (a clock tick, a log event, a status change - see
-- launcher.console's needs_frame), and presents ONLY frames that were drawn.
-- Presenting an undrawn buffer is what flickered; skipping both the
-- draw and the present leaves the front buffer displaying the last
-- frame, which this port's error handler has always relied on between
-- its 10 fps presents. Events and love.update (the RPC/FTP state
-- machines) keep running at the full loop rate.
---@return fun(): integer? step one iteration; an exit code ends the loop
function love.run()
    if love.load then
        local ok, args = pcall(love.arg.parseGameArguments, arg)
        pcall(love.load, ok and args or {}, arg)
    end
    if love.timer then love.timer.step() end
    local dt = 0
    ---@return integer? exitcode nil to keep looping, a code to quit
    return function()
        if love.event then
            love.event.pump()
            for name, a, b, c, d, e, f in love.event.poll() do
                if name == "quit" then
                    if not love.quit or not love.quit() then
                        return a or 0
                    end
                end
                -- the generic for already stopped on a nil event name
                ---@cast name string
                pcall(love.handlers[name], a, b, c, d, e, f)
            end
        end
        if love.timer then dt = love.timer.step() end
        if love.update then pcall(love.update, dt) end
        if love.graphics and love.graphics.isActive() then
            -- the hooks draw wrapper returns false for a gated frame:
            -- neither draw nor present happened, keep the front buffer
            local ok, drew = pcall(love.draw)
            if ok and drew ~= false then
                love.graphics.present()
            end
        end
        if love.timer then love.timer.sleep(0.001) end
    end
end

---@param dt number seconds since the previous step
---@return nil
function love.update(dt)
    -- The launcher's hook does the work; nothing of ours belongs here.
end

-- Returns nothing, so love.run presents the frame. Only the hooks draw
-- wrapper returns false, for a frame it gated away.
---@return nil
function love.draw()
    -- The console paints over this frame; no Balatro renderer is involved.
    love.graphics.clear(0, 0, 0, 1)
end

---@param key string
---@return nil
function love.keypressed(key)
    if key == "escape" then love.event.quit() end
end

---@param msg string the error message LÖVE caught
---@return nil never returns while a window and events remain
function love.errhand(msg)
    -- No G here, so no F_NO_ERROR_HAND: we can show the error ourselves.
    -- (The launcher replaces this with its own once hooks are installed.)
    local text = "standalone error:\n" .. tostring(msg) .. "\n\n" .. debug.traceback("", 2)
    pcall(love.filesystem.append, "launcher_log.txt", "[main] " .. text .. "\n")
    if not (love.graphics and love.event) then return end
    local font = love.graphics.newFont(14)
    if not font then return end          -- no font, no error screen to draw
    while true do
        pcall(love.event.pump)
        for e in love.event.poll() do
            if e == "quit" then return end
        end
        ---@return nil
        pcall(function()
            love.graphics.origin()
            love.graphics.clear(0, 0, 0, 1)
            love.graphics.setColor(1, 1, 1, 1)
            love.graphics.printf(text, font, 12, 12, love.graphics.getWidth() - 24)
            love.graphics.present()
        end)
        if love.timer then love.timer.sleep(0.1) end
    end
end
