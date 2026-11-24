-- Prevent the Switch from auto-sleeping while the launcher is running.
--
-- Calls nn::oe::BeginAutoSleepDisabledSection(), a zero-argument void SDK
-- function that disables the idle-timer sleep until the title exits or
-- EndAutoSleepDisabledSection() is called. Safe to call multiple times
-- (the SDK reference-counts the section).
--
-- Usage:
--   python3 rpc.py <ip> --file payloads/prevent_sleep.lua
--
-- Undo (re-enable sleep):
--   python3 rpc.py <ip> --file payloads/allow_sleep.lua

local ffi = BL.ffi
local info = BL.info
if not info then return "ERROR: native path not resolved" end

local native = require("launcher.native_call")
local sdk = info.sdk_base

-- nn::oe::BeginAutoSleepDisabledSection export offsets, per known SDK image.
local OFFSETS = {
    ["1.0.1f-FULL"] = 0x397e50,
    ["1.0.1o-FULL"] = 0x3c5590,
}

local off = OFFSETS[info.version]
if not off then
    return "ERROR: no BeginAutoSleepDisabledSection offset for " .. tostring(info.version)
end

local result, err = native.gp_invoke(ffi, love.graphics.present, info, sdk + off, {})
if not result then return "ERROR: " .. tostring(err) end

require("launcher.log").log("[SYS] auto-sleep disabled via RPC payload")
return "OK: auto-sleep disabled"
