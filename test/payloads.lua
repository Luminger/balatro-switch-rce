-- Every bundled payload is loaded, wrapped exactly as the host wraps it,
-- and RUN against the stubbed launcher. A payload is pushed by an operator
-- at a console they cannot see, so "it parses" is not enough: the contract
-- (returns a spec table, declares a name, has a callable run) and the
-- actual execution are both checked here.
---@param T table test harness
---@param H table test host
---@return nil
return function(T, H)
    local check = T.check
    local payload = require("launcher.payload")

    -- The launcher table a payload is entitled to see.
    ---@param info table? resolved image
    ---@return nil
    local function serving(info)
        rawset(_G, "__LAUNCHER", {state = "serving", info = info,
                                  ffi = require("ffi")})
    end

    -- Same wrapper as the clients' payload_chunk: a function body, so a
    -- payload needs no quoting and keeps its own line numbers.
    ---@param path string payload path
    ---@return table? spec
    ---@return string? reason
    local function load_payload(path)
        local fh = io.open(path, "rb")
        if not fh then return nil, "unreadable: " .. path end
        local source = fh:read("*a"); fh:close()
        ---@return table spec
        local chunk, err = loadstring("local spec = (function()\n" .. source
                                      .. "\nend)()\nreturn spec", "@" .. path)
        if not chunk then return nil, err end
        return chunk()
    end

    local files = {"manifest", "savedata", "accounts", "mounts"}
    for _, name in ipairs(files) do
        local path = "payloads/" .. name .. ".lua"
        local spec, err = load_payload(path)
        check(path .. " loads and returns a spec", type(spec) == "table", err)
        if type(spec) == "table" then
            check(path .. " names itself after its file", spec.payload == name)
            check(path .. " has a summary and a run function",
                  type(spec.summary) == "string" and #spec.summary > 0
                  and type(spec.run) == "function")
        end
    end

    -- --------------------------------------------------------- the contract
    -- A malformed payload must be reported, not raised from inside the
    -- server, because the operator cannot see where it failed.
    rawset(_G, "__LAUNCHER", nil)
    local bad, why = payload.invoke("not a table")
    check("a non-table payload is refused", bad == nil
          and tostring(why):find("did not return a table", 1, true) ~= nil)
    ---@return nil
    bad, why = payload.invoke({run = function() end})
    check("a payload with no name is refused", bad == nil
          and tostring(why):find("no `payload` name", 1, true) ~= nil)
    bad, why = payload.invoke({payload = "x"})
    check("a payload with no run function is refused", bad == nil
          and tostring(why):find("no `run` function", 1, true) ~= nil)

    -- Pushed into a worker (no launcher table), a payload must refuse
    -- rather than answer from a state that only resembles the launcher.
    ---@return string result
    bad, why = payload.invoke({payload = "x", run = function() return "ran" end})
    check("without a launcher state a payload refuses to run", bad == nil
          and tostring(why):find("no launcher state", 1, true) ~= nil)

    serving(nil)
    local seen
    local ok = payload.invoke({payload = "x", args = nil,
                               ---@param ctx table payload context
                               ---@param args table arguments
                               ---@return string result
                               run = function(ctx, args) seen = {ctx, args}; return "ran" end},
                              {"one", "two"})
    check("on the main thread the payload runs with ctx and args",
          ok == "ran" and seen[1].launcher ~= nil and seen[2][1] == "one"
          and seen[2][2] == "two")
    check("ctx carries the log module and a nil info when unresolved",
          seen[1].log ~= nil and seen[1].info == nil)

    -- ------------------------------------------------------------- manifest
    -- The payload that replaced the boot-time [HASH] dump has to produce
    -- the same facts on demand.
    H.files["launcher"] = {type = "directory"}
    H.files["launcher/app.lua"] = "-- app"
    H.files["launcher/log.lua"] = "-- log"
    local spec = load_payload("payloads/manifest.lua")
    serving(nil)
    local report = payload.invoke(spec, {})
    check("manifest reports the build identity",
          type(report) == "string" and report:find("^build %x+  %d+ files"))
    check("manifest lists one record per installed file",
          report:find("launcher/app.lua", 1, true) ~= nil
          and report:find("launcher/log.lua", 1, true) ~= nil)
    local columns = payload.invoke(spec, {"lines"})
    check("manifest can format as console columns",
          type(columns) == "string" and columns ~= report)

    -- ------------------------------------------------------------- savedata
    H.files["conf.lua"] = "-- conf"
    H.files["main.lua"] = "-- main"
    H.files["settings.jkr"] = "game"
    serving({profile = "balatro-1.0.1f", game = "balatro",
             identity = ".lovegame", sdk_base = 0x1000, off = {}})
    local sd = load_payload("payloads/savedata.lua")
    local verdict = payload.invoke(sd, {})
    check("savedata names the title and flags the save",
          type(verdict) == "string"
          and verdict:find("balatro-1.0.1f", 1, true) ~= nil
          and verdict:find(".lovegame", 1, true) ~= nil
          and verdict:find("exploit=true game_save=true", 1, true) ~= nil)
    local listed = payload.invoke(sd, {"files"})
    check("savedata can list every entry it found",
          listed:find("conf.lua", 1, true) ~= nil
          and #listed > #verdict)
    -- An unrecognised image still serves RPC, and the save is still
    -- readable: the payload must say which half is missing, not fail.
    serving(nil)
    local unknown = payload.invoke(sd, {})
    check("savedata still reports on an unrecognised image",
          type(unknown) == "string"
          and unknown:find("not recognised", 1, true) ~= nil
          and unknown:find("exploit=", 1, true) ~= nil)
    local acc = load_payload("payloads/accounts.lua")
    local no_image, no_image_why = payload.invoke(acc, {})
    check("accounts refuses an unrecognised image rather than guessing",
          no_image == nil and tostring(no_image_why):find("not recognised", 1, true) ~= nil)
    -- An image with no service offsets must name the missing one. Every
    -- supported image now declares svc_get_service, so strip it to make one.
    local f_off = require("launcher.offsets").by_id("balatro-1.0.1f").sdk
    serving({profile = "balatro-1.0.1f", game = "balatro", identity = ".lovegame",
             sdk_base = 0x1000,
             off = setmetatable({svc_get_service = false}, {__index = f_off})})
    local no_svc, no_svc_why = payload.invoke(acc, {})
    check("accounts names the offset an image is missing",
          no_svc == nil and tostring(no_svc_why):find("svc_get_service", 1, true) ~= nil)
    rawset(_G, "__LAUNCHER", nil)
end
