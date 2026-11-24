-- Every account on this console, with its nickname, and what this title's
-- save looks like for each of them.
--
--   python3 rpc.py <ip> --payload payloads/accounts.lua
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

        local session, session_why = service.open(ctx.ffi, call, info)
        if not session then return nil, session_why end

        local records, survey_why = accounts.survey(ctx.ffi, call, info, session)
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
