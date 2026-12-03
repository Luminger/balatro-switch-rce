---@param T table
---@return nil
return function(T)
    local old_love, old_arg = love, arg
    local old_app = package.loaded["launcher.app"]

    ---@param identity string
    ---@param expected_window integer
    ---@return nil
    local function run(identity, expected_window)
        local order, mode_calls, parsed_arg = {}, 0, nil
        local window_open = false
        love = {
            filesystem = {
                ---@return string
                getIdentity = function() return identity end,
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
                    return w == 960 and h == 540 and flags.resizable == false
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
        dofile("src/main.lua")
        love.run()

        T.check(identity .. " repairs nil arg before argument parsing",
                type(parsed_arg) == "table")
        T.check(identity .. " selects the expected window setup",
                mode_calls == expected_window)
        if expected_window > 0 then
            T.check("Gravity Circuit opens its window before launcher boot",
                    order[1] == "window" and order[2] == "boot")
        end
    end

    run(".Gravity Circuit", 1)
    run("Gravity Circuit", 1)
    run(".lovegame", 0)
    run(".arco", 0)

    love, arg = old_love, old_arg
    package.loaded["launcher.app"] = old_app
end
