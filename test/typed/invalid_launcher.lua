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
local function wrong_field()
    local verdict = savedata.classify({})
    return verdict.is_an_exploit_savegame
end

-- A string where a number is required: classify takes a listing table, and
-- describe takes the verdict it returned.
local function wrong_argument()
    return savedata.describe("not a verdict")
end

-- A love API the launcher does not use, so the stub does not declare it.
-- Reaching outside the proven surface must not type-check.
local function outside_the_proven_surface()
    return love.graphics.newParticleSystem(nil, 100)
end

return { wrong_field, wrong_argument, outside_the_proven_surface }
