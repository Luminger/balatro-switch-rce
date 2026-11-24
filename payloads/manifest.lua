-- Report the installed-file manifest: the per-file hashes that make up the
-- build identity, computed from the files actually present in savedata.
--
-- This used to be dumped into the log on every boot, which put a few dozen
-- [HASH] lines in front of every operator for the rare occasions anyone
-- needed them, and appended them to the save's log file on every launch.
-- Now it is asked for when wanted:
--
--   python3 rpc.py <ip> --payload payloads/manifest.lua
--   python3 rpc.py <ip> --payload payloads/manifest.lua -- lines
--
-- `lines` formats it the way the console used to, in columns; the default
-- returns one record per file, which is what a diff against build.py's
-- manifest file wants.
return {
    payload = "manifest",
    summary = "per-file hashes behind the build identity",
    ---@param ctx launcher.payload.context
    ---@param args string[]
    ---@return string? report
    ---@return string? reason
    run = function(ctx, args)
        local fingerprint = require("launcher.fingerprint")
        local id, count, bytes, manifest = fingerprint.compute()
        if not manifest then
            -- A worker's log/fingerprint modules are stubs, so say so
            -- rather than returning a plausible-looking empty manifest.
            return nil, ("no manifest available here (identity %s)"):format(tostring(id))
        end

        local out = {("build %s  %d files  %dB"):format(id, count, bytes)}
        if args[1] == "lines" then
            for _, line in ipairs(fingerprint.manifest_lines(manifest, 3)) do
                out[#out + 1] = line
            end
        else
            for _, entry in ipairs(manifest) do
                out[#out + 1] = ("%s  %7d  %s")
                    :format(entry.hash, entry.size, entry.path)
            end
        end
        return table.concat(out, "\n")
    end,
}
