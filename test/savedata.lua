-- What a save is, decided from its listing. The classifier is the part the
-- per-account survey will reuse against foreign saves opened over fsp-srv,
-- so it is tested as a pure function over both listing shapes, and the
-- local walk is tested for the one thing that can silently ruin it:
-- love.filesystem merges savedata with the romfs game source.
---@param T table|{check: fun(string, any, any?): nil}
---@param H table
---@return nil
return function(T, H)
    local check = T.check
    local savedata = require("launcher.savedata")

    ---@param spec [string, integer?, boolean?][]
    ---@return launcher.savedata.entry[]
    local function entries(spec)
        local out = {}
        for _, e in ipairs(spec) do
            out[#out + 1] = {path = e[1], size = e[2], directory = e[3]}
        end
        return out
    end

    -- ------------------------------------------------------------- flags
    -- Two independent flags per save. Neither claims the save is
    -- complete or that it would boot.
    local exploit = entries{
        {"conf.lua", 1515}, {"main.lua", 4078},
        {"launcher", nil, true},
        {"launcher/app.lua", 20000}, {"launcher/log.lua", 5000},
    }
    local v = savedata.classify(exploit)
    check("a launcher save flags exploit and not game_save",
          v.exploit == true and v.game_save == false)
    check("its counts and sizes are reported",
          v.files == 4 and v.directories == 1
          and v.bytes == 1515 + 4078 + 20000 + 5000
          and v.exploit_bytes == v.bytes and v.game_bytes == 0)
    check("a save that has not run is distinguished from one that has",
          v.ran == false)

    -- A partial copy is an exploited save all the same.
    v = savedata.classify(entries{{"main.lua", 4078}})
    check("one shadow alone still flags exploit",
          v.exploit == true and v.game_save == false and #v.entry_points == 1)
    v = savedata.classify(entries{{"launcher", nil, true}, {"launcher/app.lua", 1}})
    check("launcher modules without a shadow still flag exploit",
          v.exploit == true and v.game_save == false)

    -- An ordinary save of the game.
    v = savedata.classify(entries{
        {"settings.jkr", 900}, {"version.jkr", 12},
        {"1", nil, true}, {"1/save.jkr", 4000},
    })
    check("a game save flags game_save and not exploit",
          v.game_save == true and v.exploit == false
          and #v.game_files == 3 and v.game_bytes == 4912)

    -- Both at once, which is what a save keeps when the game ran first.
    v = savedata.classify(entries{
        {"conf.lua", 1}, {"main.lua", 1}, {"launcher", nil, true},
        {"launcher/app.lua", 1}, {"settings.jkr", 900},
        {"launcher_log.txt", 400},
    })
    check("a save can carry both, and the bytes are split",
          v.exploit == true and v.game_save == true and v.ran == true
          and v.game_bytes == 900 and v.exploit_bytes == 403)
    check("the launcher's own log is not counted as a game file",
          #v.game_files == 1 and v.game_files[1] == "settings.jkr"
          and v.runtime_files[1] == "launcher_log.txt")

    local empty = savedata.classify({})
    check("an empty save flags neither",
          empty.exploit == false and empty.game_save == false
          and empty.files == 0 and empty.bytes == 0)

    -- --------------------------------------------- the two listing shapes
    -- A save opened from outside is rooted one level ABOVE the identity
    -- directory, so the same contents must classify the same way.
    local outside = entries{
        {".lovegame", nil, true},
        {".lovegame/conf.lua", 1515}, {".lovegame/main.lua", 4078},
        {".lovegame/launcher", nil, true}, {".lovegame/launcher/app.lua", 20000},
    }
    v = savedata.classify(outside, ".lovegame")
    check("a foreign save rooted outside the identity dir reads the same",
          v.exploit == true and v.rooted_inside == false and v.files == 3)
    check("and a listing already inside is reported as such",
          savedata.classify(exploit, ".lovegame").rooted_inside == true)
    -- Another title's identity must not be mistaken for content.
    v = savedata.classify(entries{{".arco", nil, true}, {".arco/main.lua", 1}},
                          ".lovegame")
    -- A main.lua belonging to another title's identity is not our shadow,
    -- so it must not raise the exploit flag; it is simply content we did
    -- not put there.
    check("an unrelated identity directory does not flag exploit",
          v.exploit == false and v.game_save == true
          and v.game_files[1] == ".arco/main.lua")

    -- ----------------------------------------------------- the local walk
    H.install()
    H.files["conf.lua"] = "-- conf"
    H.files["main.lua"] = "-- main"
    H.files["launcher"] = {type = "directory"}
    H.files["launcher/app.lua"] = "-- app"
    H.files["settings.jkr"] = "game settings"
    -- The game's own romfs modules are visible through love.filesystem and
    -- must NOT be counted as save contents: that is what made an earlier
    -- fingerprint depend on 28 of Balatro's modules.
    H.files["globals.lua"] = "-- the game's own"
    H.files["engine"] = {type = "directory"}
    H.files["engine/object.lua"] = "-- the game's own"
    H.romfs["globals.lua"] = true
    H.romfs["engine"] = true
    H.romfs["engine/object.lua"] = true

    local list = savedata.list_own()
    local names = {}
    for _, e in ipairs(list) do names[e.path] = true end
    check("the local walk lists savedata", names["conf.lua"]
          and names["launcher/app.lua"] and names["settings.jkr"])
    check("the local walk excludes the romfs game source",
          not names["globals.lua"] and not names["engine/object.lua"])

    local own = savedata.own()
    check("own() flags the running title's save",
          own.exploit == true and own.game_save == true
          and own.game_files[1] == "settings.jkr")
    check("own() reports the identity of the launcher installed in it",
          own.build_id ~= nil and own.build_id:match("^%x+$") ~= nil)
    check("describe() states both flags, the counts and the game files",
          savedata.describe(own):find("exploit=true game_save=true", 1, true) ~= nil
          and savedata.describe(own):find("settings.jkr", 1, true) ~= nil)

    -- Without the means to separate savedata from romfs the answer would be
    -- wrong rather than approximate, so it refuses instead.
    local real = love.filesystem.getRealDirectory
    love.filesystem.getRealDirectory = nil
    local refused, why = savedata.list_own()
    love.filesystem.getRealDirectory = real
    check("a build that cannot separate savedata from romfs is refused",
          refused == nil and tostring(why):find("romfs", 1, true) ~= nil)
    -- A save rooted inside its identity directory can still hold content
    -- beside it, which none of the flags describe. Someone deciding whether
    -- a slot is safe to overwrite has to be told about it.
    do
        local entries = {
            {path = ".lovegame", directory = true},
            {path = ".lovegame/conf.lua", size = 10},
            {path = "BIG", size = 4000000},
            {path = "CACHEPROBE", directory = true},
        }
        local verdict = savedata.classify(entries, ".lovegame")
        check("content beside the identity directory is counted",
              verdict.outside_files == 2 and verdict.outside_bytes == 4000000)
        check("and named, so it can be looked at",
              verdict.outside[1] == "BIG" and verdict.outside[2] == "CACHEPROBE")
        check("the identity directory itself is not counted as outside it",
              verdict.outside_files == 2)
        local described = savedata.describe(verdict)
        check("a description says so even with no game files inside",
              #verdict.game_files == 0
              and tostring(described):find("beside", 1, true) ~= nil)
    end

end
