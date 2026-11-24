-- What is in this title's save, and what kind of save it is.
--
--   python3 rpc.py <ip> --payload payloads/savedata.lua
--   python3 rpc.py <ip> --payload payloads/savedata.lua files
--
-- The work is launcher.savedata, not this file: classification is needed by
-- anything that inspects a save, including the per-account survey that
-- reads other users' saves over fsp-srv. A payload only formats it.
--
-- Reported per save: whether it carries the game's own save, whether it
-- carries the exploit, and the sizes behind both. A partial copy of the
-- launcher is an exploited save all the same, so neither flag speaks to
-- whether the save would boot. `files` additionally lists every entry the
-- walk found.
return {
    payload = "savedata",
    summary = "flags and sizes for this title's own save",
    ---@param ctx launcher.payload.context
    ---@param args string[]
    ---@return string? report
    ---@return string? reason
    run = function(ctx, args)
        local savedata = require("launcher.savedata")
        local verdict, why = savedata.own()
        if not verdict then return nil, why end

        local out = {}
        if ctx.info then
            out[#out + 1] = ("title %s (%s), identity %s")
                :format(tostring(ctx.info.game), tostring(ctx.info.profile),
                        tostring(ctx.info.identity))
        else
            -- The console serves RPC on an unrecognised image too, and the
            -- save is still readable there; say which part is missing.
            out[#out + 1] = "image not recognised: save read without a profile"
        end
        out[#out + 1] = savedata.describe(verdict)

        if args[1] == "files" then
            local entries = savedata.list_own()
            for _, e in ipairs(entries or {}) do
                out[#out + 1] = e.directory and ("  dir   " .. e.path)
                    or ("  %6d %s"):format(e.size or 0, e.path)
            end
        end
        return table.concat(out, "\n")
    end,
}
