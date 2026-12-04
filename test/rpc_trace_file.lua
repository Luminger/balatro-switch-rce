-- Per-request RPC events are shown on the console but never written to the
-- save's log file.
--
-- An append to that file is a write to the save. A client polling a run
-- makes the launcher append two lines per poll, and each append lands in
-- the filesystem heap of whatever the console is measuring: measured on a
-- 1.0.1f console, sixty RPC requests left 32 KiB, then 16 KiB, then 240
-- bytes transient in fsp-srv's exp heap, the sizes the placement accounting
-- was rejecting as "drift". The worker threads were already kept off this
-- file for that reason; the RPC trace is the path that escaped.
---@param T table the suite's check register
---@param H table the harness
---@return nil
return function(T, H)
    local check = T.check
    local log = require("launcher.log")
    local app = require("launcher.app")
    log.claim_console()
    log.lines = {}
    H.files["launcher_log.txt"] = ""
    local sink = assert(app.event_sink, "the app publishes its event sink")

    sink("RPC")("command", "#1 eval target=worker 159B")
    sink("RPC")("reply", "#1 37B ok")
    sink("RPC")("reject", "#2 too large")
    sink("RPC")("connect", "192.0.2.58:5001 fd=3 1/4")
    sink("FTP")("command", "192.168.131.1:5000 USER nx")

    local file = H.log()
    local shown = table.concat(log.lines, "\n")
    check("a per-request RPC event is not written to the save",
          file:find("command #1", 1, true) == nil and
          file:find("reply #1", 1, true) == nil, file)
    check("it is still shown on the console",
          shown:find("command #1 eval target=worker 159B", 1, true) ~= nil and
          shown:find("reply #1 37B ok", 1, true) ~= nil)
    check("a rejection, being rare and worth keeping, still reaches the file",
          file:find("reject #2", 1, true) ~= nil)
    check("a connection event still reaches the file",
          file:find("connect 192.0.2.58:5001", 1, true) ~= nil)
    check("another service's events are untouched",
          file:find("USER nx", 1, true) ~= nil)
    check("a per-request event is informational on screen",
          shown:find("I [RPC] command #1", 1, true) ~= nil)
end
