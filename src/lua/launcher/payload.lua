-- Bundled payloads: one format, so the CLI can push any of them blind.
--
-- A payload is a single self-contained Lua file that RETURNS a table:
--
--     return {
--         payload = "screenshot",          -- identifier, matches the filename
--         summary = "one line, shown by the CLI",
--         run = function(ctx, args) ... end,
--     }
--
-- The host wraps the file in `(function() ... end)()` and hands the result
-- here, so a payload never has to be quoted or escaped into a chunk, and a
-- syntax error surfaces as an ordinary compile error for that file.
--
-- `run` returns a value to send back, or nil plus a reason. Raising is also
-- fine: the RPC layer turns it into an error response with a traceback.
--
-- WHERE PAYLOADS RUN: on the MAIN thread, always. The RPC server normally
-- serves from a worker whose love is a shim and whose log and fingerprint
-- modules are no-op stubs, so a payload evaluated there would answer from a
-- state that only looks like the launcher. The CLI therefore pushes with
-- eval target "main", and this module refuses anywhere else rather than
-- reporting something half-true.
local M = {}

---@class launcher.payload.context
---@field launcher table the launcher table (__LAUNCHER)
---@field info table? resolved image: sdk_base, off, profile, game, identity
---@field ffi table? the VM's ffi module
---@field log table launcher.log

---@class launcher.payload.spec
---@field payload string
---@field summary string
---@field run fun(ctx: launcher.payload.context, args: string[]): any, string?

-- What a payload is handed. Everything here may legitimately be nil: a
-- payload that needs the native path must say so itself, because the
-- console comes up and serves RPC even when the image is unknown.
---@return launcher.payload.context? ctx
---@return string? reason
function M.context()
    local launcher = rawget(_G, "__LAUNCHER")
    if not launcher then return nil, "no launcher state here: push with eval target \"main\"" end
    return {
        launcher = launcher,
        -- The resolved image: sdk_base, off, profile, game. nil when the
        -- running binary was not recognised, which is a state the console
        -- and RPC deliberately still serve in.
        info = launcher.info,
        ffi = launcher.ffi,
        log = require("launcher.log"),
    }
end

---@param why string
---@return nil, string
local function fault(why) return nil, "payload: " .. why end

-- Validate and invoke. The checks are not ceremony: a payload is pushed by
-- an operator against a console they cannot see, so a malformed file must
-- say what is wrong instead of erroring somewhere inside the server.
---@param spec any the table a payload file returned
---@param args string[]?
---@return any result
---@return string? reason
function M.invoke(spec, args)
    if type(spec) ~= "table" then
        return fault("file did not return a table (got " .. type(spec) .. ")")
    end
    if type(spec.payload) ~= "string" or spec.payload == "" then
        return fault("table has no `payload` name")
    end
    if type(spec.run) ~= "function" then
        return fault(("%s has no `run` function"):format(spec.payload))
    end
    if args ~= nil and type(args) ~= "table" then
        return fault("args must be a table")
    end
    local ctx, why = M.context()
    if not ctx then return fault(why or "no launcher state") end
    return spec.run(ctx, args or {})
end

return M
