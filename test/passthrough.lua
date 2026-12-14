-- The boot-time game passthrough: configurable chords, reaching the game's
-- own files past the save, and handing the title over.
--
-- The live button read and a real title's files can only be tried on
-- hardware or in the emulator. What is checked here is everything around
-- them: what decides WHETHER to play the game, that the hand-over happens
-- before anything of the launcher exists, and that a game that cannot be
-- reached leaves the launcher, saying why.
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
    -- The default is a stick held down: the one kind of input a title is
    -- given even when it was already held as the title started.
    check("the left stick held down asks for the game by default",
          pt.held({pad({axes = {lefty = 1.0}})}) == true)
    check("so does the right stick",
          pt.held({pad({axes = {righty = 0.8}})}) == true)
    check("a stick pushed just past the threshold counts",
          pt.held({pad({axes = {lefty = pt.STICK_THRESHOLD}})}) == true)
    check("a stick at rest, or drifting, does not",
          pt.held({pad({axes = {lefty = 0.15, leftx = -0.1}})}) == false)
    check("nor does one held in another direction",
          pt.held({pad({axes = {lefty = -1}})}) == false
          and pt.held({pad({axes = {leftx = 1}})}) == false)
    check("buttons are not part of the default",
          pt.held({pad({axes = {triggerleft = 1, triggerright = 1},
                        buttons = {a = true, leftshoulder = true}})}) == false)
    local matched, chord = pt.held({pad({axes = {righty = 1}})})
    check("the matched chord is reported", matched and chord[1] == "RS_DOWN")
    check("a non-gamepad controller is ignored",
          pt.held({pad({gamepad = false, axes = {lefty = 1}})}) == false)
    -- Every direction of both sticks has a name, by where the stick is
    -- pushed; SDL's y axes grow downwards.
    local saved = pt.CHORDS
    local directions = {LS_LEFT = {leftx = -1}, LS_RIGHT = {leftx = 1}, LS_UP = {lefty = -1},
                        LS_DOWN = {lefty = 1}, RS_LEFT = {rightx = -1}, RS_RIGHT = {rightx = 1},
                        RS_UP = {righty = -1}, RS_DOWN = {righty = 1}}
    local named, count = true, 0
    for name, axes in pairs(directions) do
        count = count + 1
        pt.CHORDS = {{name}}
        for other, other_axes in pairs(directions) do
            if pt.held({pad({axes = other_axes})}) ~= (other == name) then named = false end
        end
        if pt.held({pad({axes = axes})}) ~= true or #pt.unknown_names() ~= 0 then named = false end
    end
    check("each stick direction answers to its own name and to no other", named)
    local offered = 0
    for _ in pairs(pt.DIRECTIONS) do offered = offered + 1 end
    check("and those eight are everything a chord can be made of", offered == count and count == 8)

    -- ------------------------------------------------- a combination chord
    pt.CHORDS = {{"LS_DOWN", "RS_DOWN"}}
    check("a combo chord needs every direction held",
          pt.held({pad({axes = {lefty = 1}})}) == false
          and pt.held({pad({axes = {lefty = 1, righty = 1}})}) == true)
    check("a combo is not satisfied across two controllers",
          pt.held({pad({axes = {lefty = 1}}), pad({axes = {righty = 1}})}) == false)

    -- Buttons are not offered: a title is never told about one that was
    -- held as it started. A chord that names one could never be held, so it
    -- is reported instead of silently never happening.
    pt.CHORDS = {{"ZL"}, {"LS_DOWN", "A"}}
    check("a button in the chords is named as something that is not a direction",
          table.concat(pt.unknown_names(), ",") == "ZL,A")
    check("and holding it does nothing",
          pt.held({pad({axes = {triggerleft = 1, lefty = 1}, buttons = {a = true}})}) == false)
    pt.CHORDS = saved
    check("the default chords are all directions", #pt.unknown_names() == 0)

    -- --------------------------------------------- the game's own files
    -- A fake title: love reports where the game is, and the C library opens
    -- what is there. The save shadowing a name changes nothing about that,
    -- which is the point of going through io.
    ---@param files table<string, string> path -> contents, as the title shipped them
    ---@param source string? what love.filesystem.getSource answers
    ---@return table love_api, table io_api, table seen
    local function title(files, source)
        local seen = {opened = {}, appended = {}, pumped = 0}
        local love_api = {
            filesystem = {
                ---@return string?
                getSource = function() return source or "rom:/" end,
                ---@param name string
                ---@param line string
                ---@return boolean
                append = function(name, line)
                    seen.appended[#seen.appended + 1] = name .. ": " .. line
                    return true
                end,
            },
        }
        local io_api = {
            ---@param path string
            ---@param mode string
            ---@return table?, string?
            open = function(path, mode)
                seen.opened[#seen.opened + 1] = path .. " " .. tostring(mode)
                local contents = files[path]
                if not contents then return nil, path .. ": No such file or directory" end
                return {
                    ---@return string
                    read = function() return contents end,
                    ---@return nil
                    close = function() seen.closed = true end,
                }
            end,
        }
        return love_api, io_api, seen
    end

    local love_api, io_api, seen = title({["rom:/main.lua"] = "return 'the game', ..."})
    local text, why = pt.game_file(love_api, io_api, "main.lua")
    check("a game file is read from where love says the game is",
          text == "return 'the game', ..." and seen.opened[1] == "rom:/main.lua rb", why)
    check("and the file is closed again", seen.closed == true)
    local chunk = pt.game_chunk(love_api, io_api, "main.lua")
    check("a game chunk runs as the game's file would",
          type(chunk) == "function" and select(1, chunk("main")) == "the game"
          and select(2, chunk("main")) == "main")
    local broken_love, broken_io = title({["rom:/main.lua"] = "error('from the game')"})
    local _, raised = pcall(assert(pt.game_chunk(broken_love, broken_io, "main.lua")))
    check("its errors name the game's file, as they always did",
          tostring(raised):find("^main%.lua:1: from the game") ~= nil, raised)

    check("a source that does not end in a slash still names the file",
          pt.game_file(select(1, title({}, "/game/source")),
                       select(2, title({["/game/source/main.lua"] = "x"}, "/game/source")),
                       "main.lua") == "x")
    local missing, missing_why = pt.game_file(love_api, io_api, "nothing.lua")
    check("a file the game does not have is refused with the path and the reason",
          missing == nil and missing_why:find("rom:/nothing.lua", 1, true) ~= nil
          and missing_why:find("No such file", 1, true) ~= nil)
    check("a game that does not compile is refused",
          pt.game_chunk(select(1, title({})),
                        select(2, title({["rom:/main.lua"] = "this is not lua"})),
                        "main.lua") == nil)
    check("an empty file is refused",
          pt.game_file(love_api, select(2, title({["rom:/main.lua"] = ""})), "main.lua") == nil)
    check("no source, no io and no filesystem are each refused, not raised",
          pt.game_file(select(1, title({}, "")), io_api, "main.lua") == nil
          and pt.game_file(love_api, nil, "main.lua") == nil
          and pt.game_file({}, io_api, "main.lua") == nil)

    -- ------------------------------------------------- deciding at boot
    ---@param target table a fake love
    ---@param axes table? trigger values of its one pad; nil for no pad module
    ---@return table target
    local function with_pad(target, axes)
        target.event = {
            ---@return nil
            pump = function() target.pumped = (target.pumped or 0) + 1 end,
        }
        if axes then
            target.joystick = {
                ---@return table[]
                getJoysticks = function()
                    -- A pad reports what it was opened with until the queue
                    -- has been pumped once.
                    return {pad({axes = (target.pumped or 0) > 0 and axes or {}})}
                end,
            }
        end
        return target
    end

    local game_love, game_io = title({["rom:/main.lua"] = "return 'the game'"})
    with_pad(game_love, {lefty = 1})
    local at_boot, at_boot_why = pt.at_boot(game_love, game_io)
    check("a held chord yields the game's main.lua",
          type(at_boot) == "function" and at_boot() == "the game", at_boot_why)
    check("the pads are read after the event queue was pumped", game_love.pumped == 1)

    local idle_love, idle_io, idle_seen = title({["rom:/main.lua"] = "return 'the game'"})
    with_pad(idle_love, {})
    local nothing, no_reason = pt.at_boot(idle_love, idle_io)
    check("no chord: no game, no reason, and the game's files are not even opened",
          nothing == nil and no_reason == nil and #idle_seen.opened == 0)
    check("a title with no joystick module is simply not asked",
          pt.at_boot(with_pad(select(1, title({})), nil), idle_io) == nil)

    -- Checked once: whatever a timer would allow, nothing waits.
    local glanced = with_pad(select(1, title({})), {})
    local slept = 0
    glanced.timer = {
        ---@return number
        getTime = function() return 100 end,
        ---@param seconds number
        ---@return nil
        sleep = function(seconds) slept = slept + seconds end,
    }
    check("the pads are looked at once, after one pump, and nothing waits",
          pt.requested(glanced) == false and glanced.pumped == 1 and slept == 0)

    -- A chord that could never be held is said, and the launcher starts.
    pt.CHORDS = {{"ZR"}}
    local misnamed, misnamed_why = pt.at_boot(with_pad(select(1, title({})), {triggerright = 1}), idle_io)
    check("chords that name a button are reported at boot",
          misnamed == nil and tostring(misnamed_why):find("ZR, which is not a stick direction", 1, true) ~= nil)
    pt.CHORDS = saved

    local lost_love, lost_io = title({})
    with_pad(lost_love, {righty = 1})
    local lost, lost_why = pt.at_boot(lost_love, lost_io)
    check("a held chord and no game is nil WITH the reason",
          lost == nil and type(lost_why) == "string" and lost_why:find("rom:/main.lua", 1, true) ~= nil)

    -- ------------------------------------------------- main.lua, for real
    -- Run the shipped main.lua against a fake title, the way LÖVE requires
    -- it: once with the chord held, once without.
    ---@param axes table trigger values held at boot
    ---@param files table<string, string> the game's files
    ---@return table love_after, table seen, any result
    local function boot_main(axes, files)
        local main = assert(loadfile("src/lua/main.lua"))
        local fake_love, fake_io, record = title(files)
        with_pad(fake_love, axes)
        local old_love, old_io, old_arg = love, io, arg
        local old_app = package.loaded["launcher.app"]
        -- If main.lua reaches for the launcher, this is what it finds.
        package.loaded["launcher.app"] = {
            ---@return nil
            boot = function() record.launcher_booted = true end,
        }
        love, io, arg = fake_love, fake_io, nil
        local ran, result = pcall(main, "main")
        local arg_after = arg
        love, io, arg = old_love, old_io, old_arg
        package.loaded["launcher.app"] = old_app
        record.ran, record.arg_after = ran, arg_after
        return fake_love, record, result
    end

    -- The game's callbacks are made with loadstring so that this file's
    -- own declarations stay the only ones the annotation inventory sees.
    local game_source = [[
        local name = ...
        love.run = loadstring("return 'the loop of the game'")
        love.load = loadstring("")
        return "required as " .. tostring(name)
    ]]
    local after, record, result = boot_main({lefty = 1}, {["rom:/main.lua"] = game_source})
    check("with the chord held, main.lua is the game's main.lua",
          record.ran and result == "required as main", result)
    check("the loop LÖVE is about to enter is the game's own",
          type(after.run) == "function" and after.run() == "the loop of the game")
    check("nothing of the launcher was defined on the love table",
          after.update == nil and after.draw == nil and after.errhand == nil)
    check("the launcher was not started, and nothing was written to the save",
          record.launcher_booted == nil and #record.appended == 0)
    check("the game finds the globals as LÖVE left them", record.arg_after == nil)

    local plain, plain_record = boot_main({}, {["rom:/main.lua"] = game_source})
    check("without the chord, main.lua is the launcher's",
          plain_record.ran and type(plain.load) == "function" and type(plain.draw) == "function"
          and plain.run ~= nil and plain.run ~= after.run)
    check("and it starts the launcher only when LÖVE calls love.load",
          plain_record.launcher_booted == nil)

    local stuck, stuck_record = boot_main({righty = 1}, {})
    check("a game that was asked for and is not there leaves the launcher",
          stuck_record.ran and type(stuck.load) == "function" and type(stuck.draw) == "function")
    check("and the save's log says why",
          #stuck_record.appended == 1
          and stuck_record.appended[1]:find("launcher_log.txt: [main] not handing over to the game", 1, true) ~= nil
          and stuck_record.appended[1]:find("rom:/main.lua", 1, true) ~= nil)

    -- ------------------------------------------------- conf.lua, for real
    ---@param files table<string, string> the game's files
    ---@return table love_after, table seen
    local function boot_conf(files)
        local conf = assert(loadfile("src/lua/conf.lua"))
        local fake_love, fake_io, record = title(files)
        local old_love, old_io = love, io
        local old_app = package.loaded["launcher.app"]
        package.loaded["launcher.app"] = {
            ---@return nil
            boot = function() record.launcher_booted = true end,
        }
        love, io = fake_love, fake_io
        record.ran = pcall(conf, "conf")
        love, io = old_love, old_io
        package.loaded["launcher.app"] = old_app
        return fake_love, record
    end

    local configured, conf_record = boot_conf({["rom:/conf.lua"] = [[
        GAME_CONF_RAN_AS = ...
        love.conf = loadstring("local t = ... t.identity = 'of the game'")
    ]]})
    local settings = {}
    if configured.conf then configured.conf(settings) end
    check("the save's conf.lua is the game's conf.lua",
          conf_record.ran and settings.identity == "of the game"
          and rawget(_G, "GAME_CONF_RAN_AS") == "conf")
    rawset(_G, "GAME_CONF_RAN_AS", nil)
    check("and starts nothing of the launcher",
          conf_record.launcher_booted == nil and #conf_record.appended == 0)
    local bare, bare_record = boot_conf({})
    check("a game conf.lua that cannot be read is reported, never raised",
          bare_record.ran and bare.conf == nil and #bare_record.appended == 1
          and bare_record.appended[1]:find("[conf] the game's conf.lua did not run", 1, true) ~= nil)
    local throwing, throwing_record = boot_conf({["rom:/conf.lua"] = "error('bad conf')"})
    check("nor is one that raises",
          throwing_record.ran and throwing.conf == nil and #throwing_record.appended == 1)
end
