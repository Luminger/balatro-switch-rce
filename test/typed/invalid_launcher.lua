---@meta-test
-- NEGATIVE CONTROL for tools/check_typed_lua.sh. This file is deliberately
-- wrong and is never shipped, required or run: the checker copies it in on a
-- second pass and fails if LuaLS does NOT complain about it.
--
-- It exists because a green type check has two indistinguishable causes -
-- correct code, or a config that loaded no stubs and therefore understood
-- nothing. Each mistake below is one the launcher could plausibly make.

local savedata = require("launcher.savedata")

-- A verdict field that does not exist. This is the shape of a typo after a
-- field is renamed, which is exactly what the field check is for.
---@return any invalid_field
local function wrong_field()
    local verdict = savedata.classify({})
    return verdict.is_an_exploit_savegame
end

-- A string where a number is required: classify takes a listing table, and
-- describe takes the verdict it returned.
---@return any invalid_argument
local function wrong_argument()
    return savedata.describe("not a verdict")
end

-- A love API the launcher does not use, so the stub does not declare it.
-- Reaching outside the proven surface must not type-check.
---@return any invalid_api
local function outside_the_proven_surface()
    return love.graphics.newParticleSystem(nil, 100)
end

-- A call that omits a declared argument. This is the case that was invisible
-- for the whole life of this gate: the diagnostic was not enabled, so a call
-- passing five arguments to a six-parameter function type-checked, reached a
-- console, and refused there with a message about something else.
---@return any verdict unreachable: this call cannot be made correctly
local function too_few_arguments()
    return savedata.classify()
end

return { wrong_field, wrong_argument, outside_the_proven_surface,
         too_few_arguments }
