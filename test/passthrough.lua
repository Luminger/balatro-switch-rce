-- The boot-time game passthrough: configurable chords and running the game.
--
-- The live button read and handing a title to its own code can only be
-- tried on hardware or in the emulator, but the chord logic and the run
-- decision are injected fakes here, so what decides WHETHER to play the
-- game, and that an unstartable game just leaves the launcher, is checked.
---@param T table test runner
---@param H table harness
---@return nil
return function(T, H)
    local check = T.check
    local pt = require("launcher.passthrough")

    -- A fake controller. `axes` are analog triggers, `buttons` a set of
    -- held gamepad buttons; `gamepad` says whether it maps as a gamepad.
    ---@param spec table {gamepad?, axes?, buttons?}
    ---@return table js
    local function pad(spec)
        return {
            ---@return boolean
            isGamepad = function() return spec.gamepad ~= false end,
            ---@param _ table
            ---@param axis string
            ---@return number
            getGamepadAxis = function(_, axis) return (spec.axes or {})[axis] or 0 end,
            ---@param _ table
            ---@param button string
            ---@return boolean
            isGamepadDown = function(_, button) return (spec.buttons or {})[button] == true end,
        }
    end

    -- ------------------------------------------------------ default chords
    check("no controller, no passthrough", pt.held({}) == false)
    check("ZL alone triggers passthrough by default",
          pt.held({pad({axes = {triggerleft = 1.0}})}) == true)
    check("ZR alone triggers passthrough by default",
          pt.held({pad({axes = {triggerright = 0.8}})}) == true)
    check("a half-pulled trigger past the threshold counts",
          pt.held({pad({axes = {triggerleft = 0.5}})}) == true)
    check("a barely-touched trigger does not",
          pt.held({pad({axes = {triggerleft = 0.2}})}) == false)
    check("no trigger held, no passthrough",
          pt.held({pad({buttons = {a = true, leftshoulder = true}})}) == false)
    check("L and R are deliberately not passthrough buttons",
          pt.held({pad({buttons = {leftshoulder = true, rightshoulder = true}})}) == false)
    local matched, chord = pt.held({pad({axes = {triggerright = 1}})})
    check("the matched chord is reported", matched and chord[1] == "ZR")
    check("a non-gamepad controller is ignored",
          pt.held({pad({gamepad = false, axes = {triggerleft = 1}})}) == false)

    -- ------------------------------------------------- a combination chord
    local saved = pt.CHORDS
    pt.CHORDS = {{"ZL", "ZR"}}
    check("a combo chord needs every button held",
          pt.held({pad({axes = {triggerleft = 1}})}) == false
          and pt.held({pad({axes = {triggerleft = 1, triggerright = 1}})}) == true)
    check("a combo is not satisfied across two controllers",
          pt.held({pad({axes = {triggerleft = 1}}), pad({axes = {triggerright = 1}})}) == false)
    pt.CHORDS = {{"A", "PLUS"}}
    check("chords may be any configured buttons",
          pt.held({pad({buttons = {a = true, start = true}})}) == true
          and pt.held({pad({buttons = {a = true}})}) == false)
    pt.CHORDS = saved

    -- ------------------------------------------------------ running the game
    -- A fake love whose source main.lua installs the game's callbacks.
    ---@param present table files present in the mounted source
    ---@param chunk function? what the game main.lua does when run
    ---@return table love_api
    ---@return table seen
    local function fake_love(present, chunk)
        local seen = {mounted = nil, loaded_game = false}
        local love_api = {load = function() end}
        love_api.filesystem = {
            ---@return string
            getSource = function() return "/game/source" end,
            ---@param src string
            ---@param point string
            ---@return boolean
            mount = function(src, point) seen.mounted = {src = src, point = point}; return true end,
            ---@param path string
            ---@return table?
            getInfo = function(path) return present[path] and {type = "file"} or nil end,
            ---@param path string
            ---@return function?
            ---@return string?
            load = function(path)
                if not present[path] then return nil, "missing" end
                return chunk or function()
                    love_api.load = function() seen.loaded_game = true end
                end
            end,
        }
        return love_api, seen
    end

    local game_main = pt.SOURCE_MOUNT .. "/main.lua"
    local love_api, seen = fake_love({[game_main] = true})
    local ran, why = pt.run_game(love_api, {})
    check("run_game mounts the source and runs the game main.lua", ran == true, why)
    check("it mounts the game source at the private point",
          seen.mounted and seen.mounted.src == "/game/source"
          and seen.mounted.point == pt.SOURCE_MOUNT)
    check("it invokes the game's own love.load once", seen.loaded_game == true)

    -- When the game cannot be started, run_game reports it so main leaves
    -- the launcher up instead of a title it did not actually start.
    local no_main = pt.run_game(fake_love({}))
    check("a source without main.lua does not pretend to run the game",
          no_main == nil)
    ---@return nil
    local function explode() error("boom") end
    local raised = select(1, pt.run_game(fake_love({[game_main] = true}, explode)))
    check("a game main.lua that raises leaves the launcher, not a half-start", raised == nil)
    check("no filesystem at all reports it", pt.run_game({}) == nil)

    -- main.lua attempts passthrough first, then boots the launcher if the
    -- game did not start.
    local source = assert(io.open("src/lua/main.lua")):read("*a")
    check("main.lua attempts passthrough before booting the launcher",
          source:find("passthrough.held", 1, true)
          and source:find("passthrough.run_game", 1, true)
          and source:find("booting the launcher", 1, true))
end
