-- Production launcher tests. Run from the repository root: luajit test/run.lua
package.path = "src/lua/?.lua;src/lua/?/init.lua;" .. package.path

local H = require("test.harness")
local T = {checks=0, failures=0}
---@param name string
---@param condition any
---@param detail any?
---@return nil
function T.check(name, condition, detail)
    T.checks=T.checks+1
    if condition then print("  ok   "..name)
    else
        T.failures=T.failures+1
        print(("  FAIL %s%s"):format(name,detail and (" - "..tostring(detail)) or ""))
    end
end

-- The suite's files, and the order they run in.
--
-- ORDER MUST NOT MATTER. A module's state is a fact about the state that
-- loaded it, but one interpreter runs every file here in turn, so anything
-- left behind by one file is inherited by the next. The harness resets what
-- it owns before each file, and LAUNCHER_TEST_ORDER=reverse runs them backwards to
-- prove it: a suite that only passes in one order is testing its own order.
local FILES = {"main_boot", "log_console", "resolution", "native_core", "native_ffi",
                      "socket", "services", "worker", "rpc_host", "sync", "lock", "locked_filesystem", "cross_thread", "eval_bridge", "protocol", "app_network", "awake",
                      "timekeeping", "log_stream", "stdrequire", "setup", "svc_survey", "savedata", "mounts", "service", "domain", "filesystem", "frames", "frames_ctx", "threads", "thread_demo", "accounts", "save_install", "payloads", "passthrough"}
if os.getenv("LAUNCHER_TEST_ORDER") == "reverse" then
    for i = 1, math.floor(#FILES / 2) do
        FILES[i], FILES[#FILES - i + 1] = FILES[#FILES - i + 1], FILES[i]
    end
end

for _, name in ipairs(FILES) do
    print("== "..name)
    H.install();H.reset_modules()
    require("test."..name)(T,H)
end
if T.failures>0 then
    io.stderr:write(("%d of %d CHECKS FAILED\n"):format(T.failures,T.checks))
    os.exit(1)
end
print(("ALL %d CHECKS PASSED"):format(T.checks))
