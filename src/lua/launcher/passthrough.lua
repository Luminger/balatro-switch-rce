-- Hold a button at boot to play the game instead of the launcher.
--
-- The launcher replaces the game by shadowing its entry points from the
-- save. Hold a configured chord while the title starts and we run the
-- game's own code instead, so it plays as normal. If the game cannot be
-- started the launcher just comes up as usual.
--
-- WHY THE TRIGGERS. L and R are the convention another launcher already
-- uses, and a user who means one must not get the other; ZL and ZR are
-- easy to hit on their own. The chords are configured below in code.
local M = {}

-- The chords. Each is a list of button names that must ALL be held on one
-- controller; holding ANY chord skips the launcher. The default is either
-- trigger on its own; set it to {{"ZL", "ZR"}} to require both together,
-- or add chords of your own from the names in BUTTONS.
M.CHORDS = { {"ZL"}, {"ZR"} }

-- An analog trigger counts as held past this fraction of full pull.
M.TRIGGER_THRESHOLD = 0.5

-- The private mount point the unshadowed game source is reached through.
M.SOURCE_MOUNT = "__game_source__"

-- Button name -> "is it held on this controller". ZL/ZR are the analog
-- triggers (gamepad axes); the rest are ordinary gamepad buttons under
-- SDL's mapping, which the Switch port follows.
---@type table<string, fun(js: table): boolean>
local BUTTONS = {}

---@param axis string "triggerleft" or "triggerright"
---@return fun(js: table): boolean
local function trigger(axis)
    ---@param js table a love joystick
    ---@return boolean
    return function(js)
        if not js.getGamepadAxis then return false end
        local ok, value = pcall(js.getGamepadAxis, js, axis)
        return ok and type(value) == "number" and value >= M.TRIGGER_THRESHOLD
    end
end

---@param button string an SDL gamepad button name
---@return fun(js: table): boolean
local function pressed(button)
    ---@param js table a love joystick
    ---@return boolean
    return function(js)
        if not js.isGamepadDown then return false end
        local ok, down = pcall(js.isGamepadDown, js, button)
        return ok and down == true
    end
end

BUTTONS.ZL = trigger("triggerleft")
BUTTONS.ZR = trigger("triggerright")
BUTTONS.L = pressed("leftshoulder")
BUTTONS.R = pressed("rightshoulder")
BUTTONS.A = pressed("a")
BUTTONS.B = pressed("b")
BUTTONS.X = pressed("x")
BUTTONS.Y = pressed("y")
BUTTONS.PLUS = pressed("start")
BUTTONS.MINUS = pressed("back")
BUTTONS.L3 = pressed("leftstick")
BUTTONS.R3 = pressed("rightstick")
BUTTONS.DUP = pressed("dpup")
BUTTONS.DDOWN = pressed("dpdown")
BUTTONS.DLEFT = pressed("dpleft")
BUTTONS.DRIGHT = pressed("dpright")

M.BUTTONS = BUTTONS

-- Is every button of this chord held on one controller?
---@param js table a love joystick
---@param chord string[] button names
---@return boolean
function M.chord_held(js, chord)
    if #chord == 0 then return false end
    if not (js.isGamepad and js:isGamepad()) then return false end
    for _, name in ipairs(chord) do
        local detector = BUTTONS[name]
        if not (detector and detector(js)) then return false end
    end
    return true
end

-- Is any configured chord held on any connected controller?
---@param joysticks table[] love.joystick.getJoysticks() result
---@return boolean held
---@return string[]? chord the chord that matched
function M.held(joysticks)
    for _, chord in ipairs(M.CHORDS) do
        for _, js in ipairs(joysticks or {}) do
            if M.chord_held(js, chord) then return true, chord end
        end
    end
    return false
end

-- Run the game itself instead of the launcher.
--
-- Our main.lua shadows the game's in the save, so the game's own entry is
-- hidden. Reach the unshadowed copy by mounting the game SOURCE at a
-- private point, load its main.lua and run it. Running the chunk installs
-- the game's love callbacks over ours; because LÖVE has already called
-- love.load (this is inside it), the game's love.load is invoked once by
-- hand if the chunk defined a new one.
--
-- Each step is guarded and returns nil + a reason rather than raising, so a
-- source we cannot read just means the launcher comes up instead of the
-- game - it never hands a title to a game it did not actually start.
---@param love_api table the global love table
---@param args table? the parsed argv love.load was given
---@return boolean? ran true when the game was handed control
---@return string? reason why the game could not be run
function M.run_game(love_api, args)
    local fs = love_api and love_api.filesystem
    if not (fs and fs.mount and fs.load and fs.getInfo and fs.getSource) then
        return nil, "no filesystem to reach the game source"
    end
    local source = fs.getSource()
    if type(source) ~= "string" or source == "" then
        return nil, "the game has no readable source"
    end
    if not pcall(fs.mount, source, M.SOURCE_MOUNT) then
        return nil, "could not mount the game source"
    end
    local main = M.SOURCE_MOUNT .. "/main.lua"
    if not fs.getInfo(main) then
        return nil, "the game source has no main.lua to run"
    end
    local our_load = love_api.load
    local chunk, err = fs.load(main)
    if not chunk then return nil, "loading the game main.lua: " .. tostring(err) end
    local ok, run_err = pcall(chunk)
    if not ok then return nil, "running the game main.lua: " .. tostring(run_err) end
    -- The game defined its own callbacks. If it replaced love.load, run it
    -- once now, since LÖVE will not call love.load again.
    if type(love_api.load) == "function" and love_api.load ~= our_load then
        pcall(love_api.load, args)
    end
    return true
end

return M
