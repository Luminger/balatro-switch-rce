-- Re-enable auto-sleep after a previous prevent_sleep.lua call.
--
-- Calls nn::oe::EndAutoSleepDisabledSection(). The SDK reference-counts
-- these sections, so one End balances one Begin. If Begin was never called,
-- this is a no-op (the SDK ignores unbalanced Ends).
--
-- Usage:
--   python3 rpc.py <ip> --file payloads/allow_sleep.lua

local ffi = BL.ffi
local info = BL.info
if not info then return "ERROR: native path not resolved" end

local native = require("launcher.native_call")
local sdk = info.sdk_base

local OFFSETS = {
    ["1.0.1f-FULL"] = 0x397e60,
    ["1.0.1o-FULL"] = 0x3c55a0,
}

local off = OFFSETS[info.version]
if not off then
    return "ERROR: no EndAutoSleepDisabledSection offset for " .. tostring(info.version)
end

local result, err = native.gp_invoke(ffi, love.graphics.present, info, sdk + off, {})
if not result then return "ERROR: " .. tostring(err) end

require("launcher.log").log("[SYS] auto-sleep re-enabled via RPC payload")
return "OK: auto-sleep re-enabled"
