-- Offline gates for the REPL-only Balatro SVC survey. No real SVC is executed.
---@param T table test harness
---@return nil
return function(T)
    local check = T.check
    local ffi = require("ffi")
    local survey = dofile("test/hardware/svc_survey.lua")
    local names = survey.names()
    check("27 unique allowlisted SVCs", #names == 27)
    check("unknown SVC refused before any native call",
          survey.run("not_allowlisted"):find("REFUSED", 1, true) ~= nil)

    local old_bl, old_love = rawget(_G, "__LAUNCHER"), rawget(_G, "love")
    rawset(_G, "__LAUNCHER", {info = {version = "not-1.0.1o", sdk_base = 1}})
    ---@return nil
    rawset(_G, "love", {ffi = {raw = ffi, declare = function() error("not called") end}})
    check("unknown title image refused before reading code memory",
          survey.run("cpu"):find("REFUSED", 1, true) ~= nil)

    local image = ffi.new("uint8_t[?]", 0x168bb0)
    local base = tonumber(ffi.cast("uintptr_t", image))
    local sig = "010200d4c0035fd6" -- Ghidra: svc #0x10; ret
    for i = 1, #sig, 2 do
        image[0x168ba4 + (i - 1) / 2] = tonumber(sig:sub(i, i + 1), 16)
    end
    rawset(_G, "__LAUNCHER", {info = {version = "1.0.1o-FULL", sdk_base = base}})
    local calls = 0
    ---@param ret string return type
    ---@param args string[] argument types
    ---@param target integer native address
    ---@return function callable
    love.ffi.declare = function(ret, args, target)
        calls = calls + 1
        check("mocked SVC uses exact stub address and ABI", ret == "int32_t"
              and #args == 0 and target == base + 0x168ba4)
        ---@return integer core number
        return function() return 3 end
    end
    check("positive stub-byte gate invokes one native call",
          survey.run("cpu") == "svc=0x10 core=3" and calls == 1)
    image[0x168ba4] = 0
    check("altered stub bytes refuse call without invoking it",
          survey.run("cpu"):find("REFUSED", 1, true) ~= nil and calls == 1)
    rawset(_G, "__LAUNCHER", old_bl)
    rawset(_G, "love", old_love)
end
