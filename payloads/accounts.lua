-- Every account on this console, with its nickname, and what this title's
-- save looks like for each of them.
--
--   python3 rpc.py <ip> --payload payloads/accounts.lua
--   python3 rpc.py <ip> --payload payloads/accounts.lua contents
--
-- `contents` additionally walks each save and reports whether it carries
-- the game's own save, the exploit, or both - the same flags the running
-- title reports for its own save. It costs one directory walk per account.
--
-- Read-only throughout: no save is created, mounted for writing, written,
-- deleted or committed, and each query closes the one handle it opened.
--
-- The account the title is RUNNING AS shows up as "locked by the running
-- title": its save is held by the live mount and cannot be opened twice.
-- That refusal is how the current user is identified.
--
-- Needs an image whose profile declares the service and account offsets.
-- Where it does not, the payload says which offset is missing rather than
-- reaching for another image's addresses.
return {
    payload = "accounts",
    summary = "users, nicknames, and this title's save for each of them",
    ---@param ctx launcher.payload.context
    ---@param args string[]
    ---@return string? report
    ---@return string? reason
    run = function(ctx, args)
        local info = ctx.info
        if not info then return nil, "image not recognised; no native path" end
        local service = require("launcher.service")
        local accounts = require("launcher.accounts")

        local ok, why = service.available(info)
        if not ok then return nil, why end
        ok, why = accounts.available(info)
        if not ok then return nil, why end

        local launcher = ctx.launcher
        local call = launcher and launcher.call
        if not (call and call.declare) then
            return nil, "no native-call surface on the launcher"
        end

        local contents = args[1] == "contents"
        -- A directory read needs a receive buffer big enough for a whole
        -- batch of 0x310-byte entries; the default window is sized for
        -- space queries alone.
        local filesystem = require("launcher.filesystem")
        local window = 0x4000
        if contents then
            local wanted = filesystem.BATCH * filesystem.ENTRY_SIZE + 0x1000
            window = wanted + (0x1000 - wanted % 0x1000) % 0x1000
        end
        local session, session_why = service.open(ctx.ffi, call, info, window)
        if not session then return nil, session_why end

        local records, survey_why = accounts.survey(ctx.ffi, call, info,
                                                    session, contents)
        -- Whatever happened, nothing stays open: a leaked session handle is
        -- a live kernel object for as long as the title runs.
        local released = session.close_all()
        if not records then
            return nil, ("%s (handles closed: %d, failed: %d)")
                :format(tostring(survey_why), #released.closed, #released.failed)
        end

        local out = {("%d account(s) on this console; title %s, save identity %s")
            :format(#records, tostring(info.game), tostring(info.identity))}
        out[#out + 1] = accounts.describe(records)
        if #released.failed > 0 then
            out[#out + 1] = ("WARNING: %d handle(s) could not be closed")
                :format(#released.failed)
        end
        return table.concat(out, "\n")
    end,
}
