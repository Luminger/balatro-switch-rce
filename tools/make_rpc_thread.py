#!/usr/bin/env python3
"""Generate payloads/rpc_thread.lua.

The RPC-in-a-thread experiment payload must carry its own copy of
src/bl/rpc.lua: the deployed save still runs the pre-framing module, and
the worker VM needs the framing-capable one to speak the persistent
\\0BL1 protocol on its own port. The worker loads the other bridge/socket
modules from the deployed save (they are unchanged).

Regenerate after editing src/bl/rpc.lua:
    python3 tools/make_rpc_thread.py

test/test_rpc_thread_payload.py fails when the payload drifts from the
source, so a stale embedded copy cannot reach the console unnoticed.
"""
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]

TEMPLATE = r'''-- RPC-in-a-love.thread experiment: a second, persistent RPC server owned
-- by a worker VM, next to the untouched main RPC (:9026) and FTP.
-- GENERATED FILE - do not edit by hand; regenerate with
--   python3 tools/make_rpc_thread.py
-- Nothing here auto-loads, nothing writes the save, and the main services
-- keep running. The worker NEVER touches love.filesystem writes (worker-
-- side CommitSaveData aborts the process; evidence thread-174357).
--
-- Usage:
--   python3 rpc.py <ip> --file payloads/rpc_thread.lua     (start)
--   python3 rpc.py <ip> 'return __BL_RPC_THREAD.report()'   (status)
--   python3 rpc.py <ip> -p 9027 'return 41+1'               (legacy call)
--   python3 rpc.py <ip> -p 9027 --framed 'return 1' 'return 2' (persistent)
--   python3 rpc.py <ip> 'return __BL_RPC_THREAD.stop()'    (stop)
local stamp=require("bl.stamp")
local log=require("bl.log")
assert(BL and BL.state=="serving" and BL.info and BL.info.sdk_base
       and BL.info.off and BL.info.off.socket,"launcher not serving/resolved")
assert(stamp.compute(),"launcher changed")
do
    -- Never call methods on a previous Thread object: this port has
    -- hard-crashed once under that, and pcall does not catch native
    -- faults. Liveness is tracked via the thread-error counter instead.
    local old=rawget(_G,"__BL_RPC_THREAD")
    if old then
        local hooks=require("bl.hooks")
        local died=(hooks.thread_errors or 0)>(old.thread_errors or -1)
        assert(old.terminal or died,
            "previous worker still running: call stop() and poll report() first")
    end
end
assert(love.thread and love.thread.newThread and love.thread.getChannel,
       "love.thread unavailable in this build")

local PORT=9027
local MODS={}
for _,name in ipairs({"bl/jffi.lua","bl/ffi_call.lua",
                      "bl/socket_types.lua","bl/socket.lua"}) do
    local src=love.filesystem.read(name)
    assert(type(src)=="string" and #src>0,"cannot read "..name)
    MODS[name]=src
end
local parts={}
for k,v in pairs(BL.info.off) do
    assert(type(v)=="number","non-numeric offset: "..tostring(k))
    parts[#parts+1]=("[%q]=%d"):format(k,v)
end
local OFF_SRC="return {"..table.concat(parts,",").."}"
-- The framing-capable rpc module: newer than the deployed save's copy.
local RPC_SRC=[==[__RPC_SOURCE__]==]
-- bl/json.lua is newer than the deployed save, so it cannot be read from
-- the save and does not fit in the same 32 KiB request as rpc.lua: stage 1
-- (payloads/rpc_thread_stage1.lua) leaves it in this global.
local JSON_SRC=rawget(_G,"__BL_EXP_JSON")
assert(type(JSON_SRC)=="string" and #JSON_SRC>0,
       "run payloads/rpc_thread_stage1.lua first (json codec not staged)")
local WORKER=[==[__WORKER_SOURCE__]==]

local ctl=love.thread.getChannel("blrpcx_ctl")
local status=love.thread.getChannel("blrpcx_status")
while ctl:peek() do ctl:pop() end
while status:peek() do status:pop() end
for _,name in ipairs({"bl/jffi.lua","bl/ffi_call.lua",
                      "bl/socket_types.lua","bl/socket.lua"}) do
    ctl:push("module") ctl:push(name) ctl:push(MODS[name])
end
ctl:push("module") ctl:push("bl/json.lua") ctl:push(JSON_SRC)
ctl:push("module") ctl:push("bl/rpc.lua") ctl:push(RPC_SRC)
ctl:push("sdk_base") ctl:push(BL.info.sdk_base)
ctl:push("off") ctl:push(OFF_SRC)
ctl:push("port") ctl:push(PORT)
ctl:push("go")

local thread
local filedata=love.filesystem.newFileData(WORKER,"rpc_thread_worker.lua")
local ok,t=pcall(love.thread.newThread,filedata)
if not (ok and t) then ok,t=pcall(love.thread.newThread,WORKER) end
assert(ok and t,"newThread failed: "..tostring(t))
local exp={thread=t,ctl=ctl,status=status,port=PORT,
           thread_errors=require("bl.hooks").thread_errors or 0,terminal=false}
function exp.report()
    local lines={}
    while true do
        local ok2,m=pcall(function() return status:peek() end)
        if not ok2 or m==nil then break end
        status:pop()
        lines[#lines+1]=tostring(m)
        if tostring(m):find("STOPPED",1,true)
           or tostring(m):find("FATAL",1,true) then
            exp.terminal=true
        end
    end
    if #lines==0 then return "(no worker messages yet)" end
    return table.concat(lines,"\n")
end
function exp.stop() ctl:push("stop") return "stop requested; poll report()" end
_G.__BL_RPC_THREAD=exp
t:start()
-- Every worker status line is mirrored into bl_log as it arrives, so a
-- hard crash still leaves the last completed phase readable after reboot.
local deadline=love.timer.getTime()+5
local lines={}
while love.timer.getTime()<deadline do
    local done=false
    while true do
        local ok2,m=pcall(function() return status:peek() end)
        if not ok2 or m==nil then break end
        status:pop()
        m=tostring(m)
        lines[#lines+1]=m
        log.log("[RPCX] "..m)
        if m:find("READY",1,true) or m:find("FATAL",1,true) then done=true end
        if m:find("FATAL",1,true) or m:find("STOPPED",1,true) then
            exp.terminal=true
        end
    end
    if done then break end
    love.timer.sleep(0.05)
end
local last=(#lines>0) and table.concat(lines,"\n") or "(no worker messages)"
return ("RPC THREAD EXPERIMENT port=%d\n%s"):format(PORT,last)
'''

WORKER = r'''-- Worker RPC experiment: an independent LuaJIT VM owning a second RPC
-- listener. Never writes the save; all status flows back over channels.
-- Channels are process-global by name: this port's Thread:start() does not
-- forward varargs into the worker chunk, so they are looked up, not passed.
local ctl=love.thread.getChannel("blrpcx_ctl")
local status=love.thread.getChannel("blrpcx_status")
local function log(m) status:push(tostring(m)) end
local function fatal(m) log("FATAL "..tostring(m)) end
local mods,SDK,OFF_SRC,PORT={},nil,nil,nil
while true do
    local m=ctl:pop()
    if m=="go" then break
    elseif m=="module" then local n=ctl:pop() mods[n]=ctl:pop()
    elseif m=="sdk_base" then SDK=ctl:pop()
    elseif m=="off" then OFF_SRC=ctl:pop()
    elseif m=="port" then PORT=ctl:pop()
    else log("cfg-ignore "..tostring(m)) end
end
if not (SDK and OFF_SRC and PORT) then fatal("incomplete config") return end
log(("config port=%d sdk=0x%x"):format(PORT,SDK))

-- Module loading with a require shim: bl.log is stubbed so nothing in this
-- VM can append to the save, and every module comes from the channel.
package.loaded["bl.log"]={log=function()end,phase=function()end,try=function()end}
if bit and package.loaded["bit"]==nil then package.loaded["bit"]=bit end
local function loadmod(filekey,reqname)
    local src=assert(mods[filekey],"missing module source "..filekey)
    local chunk=assert(loadstring(src,"@worker/"..filekey))
    local mod=assert(chunk())
    package.loaded[reqname]=mod
    return mod
end
loadmod("bl/json.lua","bl.json")
local jffi=loadmod("bl/jffi.lua","bl.jffi")
local ffi_call=loadmod("bl/ffi_call.lua","bl.ffi_call")
loadmod("bl/socket_types.lua","bl.socket_types")
local socket=loadmod("bl/socket.lua","bl.socket")
local rpc=loadmod("bl/rpc.lua","bl.rpc")
log("phase:modules-loaded")

-- Worker states do not preload the ffi global; main gets it the same way
-- (app.lua pcall(require,"ffi")).
local ffiok,ffi=pcall(require,"ffi")
assert(ffiok and type(ffi)=="table" and ffi.cast and ffi.new,
       "no ffi module in worker state")
local victim=love.filesystem.getInfo
assert(type(victim)=="function","no worker victim function")
local info={sdk_base=SDK,off=assert(loadstring(OFF_SRC,"@worker/off"))()}
local call=ffi_call.gp_invoke

-- Bridge sanity: the ARM generic timer, read twice through this VM's own
-- bridge, must return nonzero strictly increasing values. Byte-gated to the
-- 1.0.1o SDK image (same profile as the fs-race worker code tables).
local TICK_OFF,TICK_HEX=1274432,"20e03bd5c0035fd6"
assert(TICK_OFF>=0 and TICK_OFF+8<=0x601a40,"tick offset outside sdk")
do
    local p=ffi.cast("const uint8_t*",ffi.cast("uintptr_t",SDK+TICK_OFF))
    local hex={}
    for i=0,7 do hex[#hex+1]=("%02x"):format(tonumber(p[i])) end
    assert(table.concat(hex)==TICK_HEX,"tick gadget mismatch")
end
local t1=call(ffi,victim,info,SDK+TICK_OFF,{})
local t2=call(ffi,victim,info,SDK+TICK_OFF,{})
if not (t1 and t2) then fatal("tick dispatch failed") return end
local v1,v2=tonumber(t1.raw),tonumber(t2.raw)
if not (v1 and v2 and v1>0 and v2>v1) then
    fatal(("tick not monotonic: %s %s"):format(tostring(v1),tostring(v2)))
    return
end
log(("bridge ok: tick %d < %d"):format(v1,v2))

-- Socket adapter. The process-global nifm/bsd:u state was initialized on
-- the main thread; this VM performs raw socket operations, which is the
-- previously untested bsd:u thread-affinity question.
local adapter=socket.new(ffi,victim,info,call)
adapter.initialized=true
local listener,why=adapter:listener(PORT,4)
if not listener then fatal("listener: "..tostring(why)) return end
log(("listener fd=%d port=%d (worker-thread bind)"):format(listener,PORT))
local io=adapter:transport()

local clock=(love.timer and love.timer.getTime) or os.clock
local server=rpc.new(io,listener,{clock=clock,idle_timeout=30})
_G.__WORKER={adapter=adapter,server=server,info=info,port=PORT}
log("READY worker rpc on port "..PORT.." (JSONRPC/1)")
local conns=0
while true do
    if ctl:peek()=="stop" then ctl:pop() break end
    local ev=server:step()
    if ev=="accepted" then conns=conns+1 log("conn "..conns) end
    if love.timer and love.timer.sleep then love.timer.sleep(0.01) end
end
-- Release the listener and any open client so a restart can rebind the port.
if server.client then pcall(function() io.close(server.client.fd) end) end
pcall(function() io.close(listener) end)
log("STOPPED conns="..conns)
'''


def main() -> None:
    rpc_src = (ROOT / "src/bl/rpc.lua").read_text()
    json_src = (ROOT / "src/bl/json.lua").read_text()
    assert "]==]" not in rpc_src, "rpc.lua grew a long-bracket terminator"
    assert "]==]" not in json_src, "json.lua grew a long-bracket terminator"
    out = (TEMPLATE
           .replace("__RPC_SOURCE__", rpc_src)
           .replace("__WORKER_SOURCE__", WORKER))
    (ROOT / "payloads/rpc_thread.lua").write_text(out)
    print(f"wrote payloads/rpc_thread.lua ({len(out)} bytes)")
    # Stage 1: stash the json codec where the main payload can hand it to
    # the worker. Kept separate only because rpc.lua + json.lua together
    # exceed the deployed launcher's 32 KiB request cap.
    stage1 = (
        "-- Stage 1 for the rpc_thread experiment: stage the json codec.\n"
        "-- GENERATED FILE - regenerate with tools/make_rpc_thread.py.\n"
        "-- The deployed save predates bl/json.lua, so the worker receives it\n"
        "-- over a channel from this main-state global.\n"
        "_G.__BL_EXP_JSON=[==[" + json_src + "]==]\n"
        'return "json codec staged: "..#__BL_EXP_JSON\n'
    )
    (ROOT / "payloads/rpc_thread_stage1.lua").write_text(stage1)
    print(f"wrote payloads/rpc_thread_stage1.lua ({len(stage1)} bytes)")


if __name__ == "__main__":
    main()
