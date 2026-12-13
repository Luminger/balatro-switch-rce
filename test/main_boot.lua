---@param T table
---@return nil
return function(T)
    local old_love, old_arg = love, arg
    local old_app = package.loaded["launcher.app"]

    -- The discriminator is the actual window state, never the title: a
    -- title whose own conf.lua already opened a window needs nothing; a
    -- title whose romfs conf suppressed it (no window) gets one opened.
    ---@param label string scenario name, for the check text
    ---@param conf_opened_window boolean whether our conf.lua already opened one
    ---@param expected_window integer how many setMode calls main.lua should make
    ---@return nil
    local function run(label, conf_opened_window, expected_window)
        local order, mode_calls, parsed_arg = {}, 0, nil
        local window_open = conf_opened_window
        love = {
            filesystem = {
                ---@param name string
                ---@param text string
                ---@return nil
                append = function() end,
            },
            window = {
                ---@return boolean
                isOpen = function() return window_open end,
                ---@param w integer
                ---@param h integer
                ---@param flags table
                ---@return boolean
                setMode = function(w, h, flags)
                    mode_calls = mode_calls + 1
                    order[#order + 1] = "window"
                    window_open = true
                    return w == 0 and h == 0 and flags.resizable == false
                end,
                ---@return nil
                setTitle = function() end,
            },
            arg = {
                ---@param value table
                ---@return table
                parseGameArguments = function(value)
                    parsed_arg = value
                    return {}
                end,
            },
            timer = {
                ---@return number
                step = function() return 0 end,
            },
        }
        package.loaded["launcher.app"] = {
            ---@return nil
            boot = function() order[#order + 1] = "boot" end,
        }
        arg = nil
        dofile("src/lua/main.lua")
        love.run()

        T.check(label .. " repairs nil arg before argument parsing",
                type(parsed_arg) == "table")
        T.check(label .. " selects the expected window setup",
                mode_calls == expected_window)
        if expected_window > 0 then
            T.check(label .. " opens its window before launcher boot",
                    order[1] == "window" and order[2] == "boot")
        end
    end

    -- A title whose romfs conf.lua suppressed the window (no window yet).
    run("suppressed-window title", false, 1)
    -- A title whose own (shadowed) conf.lua already opened the 0x0 window.
    run("conf-opened-window title", true, 0)

    love, arg = old_love, old_arg
    package.loaded["launcher.app"] = old_app
end
