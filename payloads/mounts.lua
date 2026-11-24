-- List the filesystem mounts this process has, read straight out of the
-- SDK's mount table.
--
--   python3 rpc.py <ip> --payload payloads/mounts.lua
--
-- Costs nothing but aligned memory reads: no native call, no service
-- session, no handle. That makes it the one inspection that still works
-- when the native-call bridge did not come up, which is exactly when you
-- want to know whether the save is mounted at all.
return {
    payload = "mounts",
    summary = "the SDK filesystem mounts this process holds",
    ---@param ctx launcher.payload.context
    ---@param args string[]
    ---@return string? report
    ---@return string? reason
    run = function(ctx, args)
        local info = ctx.info
        if not info then return nil, "image not recognised; no mount table offset" end
        local mounts = require("launcher.mounts")
        local entries, why = mounts.list(ctx.ffi, info)
        if not entries then return nil, why end

        local out = {("%d mount(s); save identity %s")
            :format(#entries, tostring(info.identity))}
        out[#out + 1] = mounts.describe(entries)
        -- The launcher's own save is the one mount it can write, so its
        -- absence is worth stating rather than leaving to be noticed.
        if not mounts.find(ctx.ffi, info, "save") then
            out[#out + 1] = "WARNING: no \"save\" mount; savedata is not writable"
        end
        return table.concat(out, "\n")
    end,
}
