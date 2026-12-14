-- Hold a stick as the title starts to play the game instead of the
-- launcher.
--
-- The launcher takes a title over by one file: a main.lua in the save,
-- which LÖVE finds ahead of the game's own. Hold a configured chord while
-- the title starts and that main.lua does nothing but hand over to the
-- game's: it reads the game's main.lua from where the game shipped it,
-- runs it in its place, and returns. LÖVE carries on from there exactly as
-- it would have without the launcher - the game's own love.run, love.load
-- and callbacks, in a Lua state nothing of the launcher has touched.
--
-- A STICK, NOT A BUTTON. The obvious gesture is the one Atmosphere uses
-- for its own overrides: hold a button while the title starts. A title
-- cannot see that. On the console a BUTTON that is already down when the
-- title is given the pads is not reported to it for as long as it stays
-- down. Measured on an OLED, with ZL held from the user-selection screen:
-- LÖVE read 0 for nine seconds into the title, and so did the SDK's own
-- nn::hid::GetNpadState, called directly - the system withholds it, not
-- SDL and not LÖVE. (Atmosphere reads the pads as a system module, which
-- is not held to this.) A STICK is not withheld: pushed down from the same
-- screen and held, it read full deflection on the first look.
--
-- So a chord is made of stick directions and nothing else, and it is
-- checked ONCE, at the moment the title starts: nothing waits, nothing is
-- shown. Buttons are not offered at all. One pressed after the title has
-- the pads is reported, but then it would have to be down at exactly the
-- instant of that one look, which nobody can aim for; and watching the
-- pads long enough to catch a tap is a wait at every start. (An emulator
-- withholds nothing, so nothing about this can be seen there.)
--
-- WHY IT IS DECIDED IN main.lua's FIRST LINES, and not in love.load. By
-- love.load LÖVE is already inside a love.run - the launcher's - and the
-- game's would never run; and anything the launcher sets up before then
-- (its hooks on the love table, its clock, its require) the game would
-- inherit. Decided first, there is nothing to inherit.
--
-- WHY THE FILE IS READ THROUGH io AND NOT love.filesystem. The save is
-- searched before the game, so love.filesystem only ever answers with the
-- launcher's main.lua; and it refuses to mount the game's source a second
-- time anywhere else (it mounts archives out of the save and nothing
-- else). The game's files are still where the title put them, under the
-- mount name LÖVE reports as its source, and the C library opens that
-- directly.
--
local M = {}

-- The chords. Each is a list of stick directions that must ALL be held on
-- one controller; ANY chord gives the title to the game. The default is
-- either stick held down. Set it to {{"LS_DOWN", "RS_DOWN"}} to require
-- both together, or make chords of your own from the names in DIRECTIONS.
M.CHORDS = { {"LS_DOWN"}, {"RS_DOWN"} }

-- A stick counts as held in a direction past this fraction of full
-- deflection along it. Well clear of a stick at rest or drifting.
M.STICK_THRESHOLD = 0.6

-- Direction name -> "is the stick held that way on this controller".
---@type table<string, fun(js: table): boolean>
local DIRECTIONS = {}

---@param axis string "leftx", "lefty", "rightx" or "righty"
---@param sign integer 1 or -1: which way along the axis
---@return fun(js: table): boolean
local function stick(axis, sign)
    ---@param js table a love joystick
    ---@return boolean
    return function(js)
        if not js.getGamepadAxis then return false end
        local ok, value = pcall(js.getGamepadAxis, js, axis)
        return ok and type(value) == "number" and value * sign >= M.STICK_THRESHOLD
    end
end

-- Named for where the stick is pushed. SDL's axes grow to the right and
-- DOWN, so a stick pushed down reads +1 on its y axis.
for name, axes in pairs({LS = {"leftx", "lefty"}, RS = {"rightx", "righty"}}) do
    DIRECTIONS[name .. "_LEFT"] = stick(axes[1], -1)
    DIRECTIONS[name .. "_RIGHT"] = stick(axes[1], 1)
    DIRECTIONS[name .. "_UP"] = stick(axes[2], -1)
    DIRECTIONS[name .. "_DOWN"] = stick(axes[2], 1)
end

M.DIRECTIONS = DIRECTIONS

-- The names in CHORDS that are not stick directions. A chord with one in
-- it could never be held, so it is said rather than left to never happen.
---@return string[] unknown empty when every name is a direction
function M.unknown_names()
    local unknown = {}
    for _, chord in ipairs(M.CHORDS) do
        for _, name in ipairs(chord) do
            if not DIRECTIONS[name] then unknown[#unknown + 1] = tostring(name) end
        end
    end
    return unknown
end

-- Is every direction of this chord held on one controller?
---@param js table a love joystick
---@param chord string[] direction names
---@return boolean
function M.chord_held(js, chord)
    if #chord == 0 then return false end
    if not (js.isGamepad and js:isGamepad()) then return false end
    for _, name in ipairs(chord) do
        local detector = DIRECTIONS[name]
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

-- Is a chord held as the title starts?
--
-- One look, after one pump of the event queue, which is what refreshes the
-- pads. Pumping takes nothing from whoever runs next - events are moved
-- into LÖVE's queue, not consumed, and the first thing any love.run does is
-- pump.
---@param love_api table the global love table
---@return boolean held
function M.requested(love_api)
    local joystick = love_api and love_api.joystick
    if not (joystick and joystick.getJoysticks) then return false end
    if love_api.event and love_api.event.pump then pcall(love_api.event.pump) end
    local ok, joysticks = pcall(joystick.getJoysticks)
    return ok and (M.held(joysticks)) or false
end

-- One of the game's own files, as the game shipped it, whatever the save
-- has by the same name.
---@param love_api table the global love table
---@param io_api table the io library
---@param name string a path inside the game, e.g. "main.lua"
---@return string? text the file's contents
---@return string? reason why it could not be read
function M.game_file(love_api, io_api, name)
    local fs = love_api and love_api.filesystem
    if not (fs and fs.getSource) then return nil, "no love.filesystem to ask for the game's source" end
    local source = fs.getSource()
    if type(source) ~= "string" or source == "" then
        return nil, "the game has no source directory"
    end
    if not (io_api and io_api.open) then return nil, "this Lua state has no io library" end
    if source:sub(-1) ~= "/" then source = source .. "/" end
    local file, why = io_api.open(source .. name, "rb")
    if not file then
        return nil, ("cannot open %s%s: %s"):format(source, name, tostring(why))
    end
    local text = file:read("*a")
    file:close()
    if type(text) ~= "string" or #text == 0 then
        return nil, ("%s%s is empty"):format(source, name)
    end
    return text
end

-- One of the game's own Lua files, compiled and named as LÖVE would have
-- named it, so the game's tracebacks read as they always did.
---@param love_api table the global love table
---@param io_api table the io library
---@param name string a path inside the game, e.g. "main.lua"
---@return function? chunk
---@return string? reason why there is none
function M.game_chunk(love_api, io_api, name)
    local text, why = M.game_file(love_api, io_api, name)
    if not text then return nil, why end
    local chunk, err = loadstring(text, "@" .. name)
    if not chunk then return nil, "the game's " .. name .. " does not compile: " .. tostring(err) end
    return chunk
end

-- What main.lua asks in its first lines: is the game wanted instead, and
-- if so, here is its main.lua to run.
--
-- nil with no reason means no chord was held and the launcher should start.
-- nil WITH a reason means the launcher starts and says why: the game was
-- asked for and cannot be reached, or the chords name something that is not
-- a stick direction and so could never be held. A title that showed nothing
-- at all would be worse than the wrong one.
---@param love_api table the global love table
---@param io_api table the io library
---@return function? game_main the game's main.lua, ready to run
---@return string? reason set when the game was asked for and is not there
function M.at_boot(love_api, io_api)
    local unknown = M.unknown_names()
    if #unknown > 0 then
        return nil, "launcher.passthrough.CHORDS names " .. table.concat(unknown, ", ")
            .. ", which is not a stick direction"
    end
    if not M.requested(love_api) then return nil end
    return M.game_chunk(love_api, io_api, "main.lua")
end

return M
