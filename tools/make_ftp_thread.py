#!/usr/bin/env python3
"""Generate payloads/ftp_thread.lua.

The FTP-in-a-love.thread experiment: a worker VM owning a second FTP
server on :5010 (control) / :5011 (PASV), next to the untouched main FTP
(:5000/:5001) and RPC (:9026). The worker's love.filesystem is used
directly - worker states are not wrapped by the launcher's main-state
write guard, and worker-side read, write and remove were all
hardware-verified (the old thread-174357 'worker writes abort' evidence
was confounded by that run's invalid Thread:start argument).

Mounts: the worker loads the fs-race service chain and exposes other
users' Account saves under save/account/<uid> via cmd51 IPC clones
(fs-race lib/savefs.lua). The current user's save is the root view
(the SDK mount), so a TargetLocked uid is skipped. The uid list comes
from _G.__BL_FTP_MOUNT_UIDS at upload time or the embedded default.

Regenerate after editing src/bl/ftp.lua, src/bl/ftp_server.lua, any of
the embedded fs-race modules, or lib/savefs.lua:
    python3 tools/make_ftp_thread.py

test/test_ftp_thread_payload.py fails when the payload drifts.
"""
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
FS_RACE = ROOT.parent / "balatro-fs-race"
FS_SERVICE_MODULES = [
    "payloads/fs/ipc_packet.lua",
    "payloads/fs/path_packet.lua",
    "payloads/fs/domain_packet.lua",
    "payloads/fs/service_prepare.lua",
    "payloads/fs/service_open.lua",
    "payloads/fs/service_init.lua",
    "payloads/fs/svc.lua",
    "payloads/fs/race/lib/savefs.lua",
]

TEMPLATE = r'''-- FTP-in-a-love.thread experiment: a second FTP server owned by a worker
-- VM, next to the untouched main FTP (:5000/:5001) and RPC (:9026).
-- GENERATED FILE - do not edit by hand; regenerate with
--   python3 tools/make_ftp_thread.py
-- Nothing here auto-loads and the main services keep running. The worker
-- uses love.filesystem DIRECTLY (worker states bypass the main-state
-- write guard) and mounts other users' saves via fsp-srv cmd51 clones.
--
-- Mount targets are the non-current account uids; override per run:
--   rpc.py <ip> '_G.__BL_FTP_MOUNT_UIDS={"<uid>",...}'
--   rpc.py <ip> --file payloads/ftp_thread.lua
--   ftp://<ip>:5010/save/account/<uid>/
--
-- Usage:
--   python3 rpc.py <ip> --file payloads/ftp_thread.lua     (start)
--   python3 rpc.py <ip> 'return __BL_FTP_THREAD.report()'   (status)
--   python3 rpc.py <ip> 'return __BL_FTP_THREAD.stop()'    (stop)
local stamp=require("bl.stamp")
local log=require("bl.log")
assert(BL and BL.state=="serving" and BL.info and BL.info.sdk_base
       and BL.info.off and BL.info.off.socket,"launcher not serving/resolved")
assert(stamp.compute(),"launcher changed")
do
    -- Never call methods on a previous Thread object: this port has
    -- hard-crashed under that. Liveness via the thread-error counter.
    local old=rawget(_G,"__BL_FTP_THREAD")
    if old then
        local hooks=require("bl.hooks")
        local died=(hooks.thread_errors or 0)>(old.thread_errors or -1)
        assert(old.terminal or died,
            "previous worker still running: call stop() and poll report() first")
    end
end
assert(love.thread and love.thread.newThread and love.thread.getChannel,
       "love.thread unavailable in this build")

local CONTROL_PORT, PASV_PORT = 5010, 5011
local MODS={}
for _,name in ipairs({"bl/jffi.lua","bl/ffi_call.lua",
                      "bl/socket_types.lua","bl/socket.lua"}) do
    local src=love.filesystem.read(name)
    assert(type(src)=="string" and #src>0,"cannot read "..name)
    MODS[name]=src
end
-- Mount target accounts: the non-current users whose saves the FTP server
-- exposes under save/account/<uid>. Override per run by setting
-- _G.__BL_FTP_MOUNT_UIDS (array of 32-hex uid strings) before uploading
-- this payload; the default is this console's known account list.
local DEFAULT_MOUNT_UIDS={
    "REDACTED_UID",
    "REDACTED_UID",
    "REDACTED_UID",
    "REDACTED_UID",
}
local MOUNT_UIDS=rawget(_G,"__BL_FTP_MOUNT_UIDS") or DEFAULT_MOUNT_UIDS
assert(type(MOUNT_UIDS)=="table","__BL_FTP_MOUNT_UIDS must be an array")
local FTP_SRC=[==[__FTP_SOURCE__]==]
local FTP_SERVER_SRC=[==[__FTP_SERVER_SOURCE__]==]
__FS_SOURCES__
local WORKER=[==[__WORKER_SOURCE__]==]

local ctl=love.thread.getChannel("blftpx_ctl")
local status=love.thread.getChannel("blftpx_status")
while ctl:peek() do ctl:pop() end
while status:peek() do status:pop() end
for _,name in ipairs({"bl/jffi.lua","bl/ffi_call.lua",
                      "bl/socket_types.lua","bl/socket.lua"}) do
    ctl:push("module") ctl:push(name) ctl:push(MODS[name])
end
ctl:push("module") ctl:push("bl/ftp.lua") ctl:push(FTP_SRC)
ctl:push("module") ctl:push("bl/ftp_server.lua") ctl:push(FTP_SERVER_SRC)
__FS_MODULE_PUSH__
ctl:push("sdk_base") ctl:push(BL.info.sdk_base)
local parts={}
for k,v in pairs(BL.info.off) do
    assert(type(v)=="number","non-numeric offset: "..tostring(k))
    parts[#parts+1]=("[%q]=%d"):format(k,v)
end
ctl:push("off") ctl:push("return {"..table.concat(parts,",").."}")
ctl:push("control_port") ctl:push(CONTROL_PORT)
ctl:push("pasv_port") ctl:push(PASV_PORT)
ctl:push("mount_uids") ctl:push(#MOUNT_UIDS)
for _,uid in ipairs(MOUNT_UIDS) do ctl:push(uid) end
ctl:push("go")

local thread
local filedata=love.filesystem.newFileData(WORKER,"ftp_thread_worker.lua")
local ok,t=pcall(love.thread.newThread,filedata)
if not (ok and t) then ok,t=pcall(love.thread.newThread,WORKER) end
assert(ok and t,"newThread failed: "..tostring(t))
local exp={thread=t,ctl=ctl,status=status,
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
_G.__BL_FTP_THREAD=exp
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
        log.log("[FTPX] "..m)
        if m:find("READY",1,true) or m:find("FATAL",1,true) then done=true end
        if m:find("FATAL",1,true) or m:find("STOPPED",1,true) then
            exp.terminal=true
        end
    end
    if done then break end
    love.timer.sleep(0.05)
end
local last=(#lines>0) and table.concat(lines,"\n") or "(no worker messages)"
return ("FTP THREAD EXPERIMENT control=%d pasv=%d\n%s")
    :format(CONTROL_PORT,PASV_PORT,last)
'''

WORKER = r'''-- Worker FTP experiment: an independent LuaJIT VM owning a second FTP
-- server with account-save mounts. Channels by name (Thread:start
-- forwards no varargs on this port). Uses love.filesystem directly and
-- fsp-srv cmd51 clones for other users' saves.
local ctl=love.thread.getChannel("blftpx_ctl")
local status=love.thread.getChannel("blftpx_status")
local function log(m) status:push(tostring(m)) end
local function fatal(m) log("FATAL "..tostring(m)) end
local mods,SDK,CONTROL_PORT,PASV_PORT,OFF_SRC={},nil,nil,nil,nil
local MOUNT_UIDS={}
while true do
    local m=ctl:pop()
    if m=="go" then break
    elseif m=="module" then local n=ctl:pop() mods[n]=ctl:pop()
    elseif m=="sdk_base" then SDK=ctl:pop()
    elseif m=="control_port" then CONTROL_PORT=ctl:pop()
    elseif m=="pasv_port" then PASV_PORT=ctl:pop()
    elseif m=="off" then OFF_SRC=ctl:pop()
    elseif m=="mount_uids" then
        local n=ctl:pop()
        for _=1,n do MOUNT_UIDS[#MOUNT_UIDS+1]=ctl:pop() end
    else log("cfg-ignore "..tostring(m)) end
end
if not (SDK and CONTROL_PORT and PASV_PORT and OFF_SRC) then
    fatal("incomplete config") return end
log(("config control=%d pasv=%d sdk=0x%x"):format(CONTROL_PORT,PASV_PORT,SDK))

package.loaded["bl.log"]={log=function()end,phase=function()end,try=function()end}
if bit and package.loaded["bit"]==nil then package.loaded["bit"]=bit end
local function loadmod(filekey,reqname)
    local src=assert(mods[filekey],"missing module source "..filekey)
    local chunk=assert(loadstring(src,"@worker/"..filekey))
    local mod=assert(chunk())
    package.loaded[reqname]=mod
    return mod
end
local jffi=loadmod("bl/jffi.lua","bl.jffi")
local ffi_call=loadmod("bl/ffi_call.lua","bl.ffi_call")
loadmod("bl/socket_types.lua","bl.socket_types")
local socket=loadmod("bl/socket.lua","bl.socket")
loadmod("bl/ftp.lua","bl.ftp")
local ftp_server=loadmod("bl/ftp_server.lua","bl.ftp_server")

local ffiok,ffi=pcall(require,"ffi")
assert(ffiok and type(ffi)=="table" and ffi.cast,"no ffi module in worker state")
local info={sdk_base=SDK,version="1.0.1o-FULL",
    off=assert(loadstring(OFF_SRC,"@worker/off"))()}

-- Main-state compatibility shims for the fs service chain: those modules
-- assert a launcher environment a worker does not have. BL.info must carry
-- the launcher's gadget offset table (the bridge needs it), and the victim
-- trick covers love.graphics.present: a victim only needs to BE a
-- lua_CFunction - its body never executes (jffi redirects the GCfunc
-- before dispatch). Workers have no love.graphics, so present points at a
-- real worker C function.
BL={state="serving",ffi=ffi,info=info,log={build_id="ftp-worker"}}
package.loaded["bl.stamp"]={compute=function() return "ftp-worker" end}
rawset(_G,"__BL_FS_GUARD",{mode="installed",verify=function() return true end,
    root="/NS2_FTPWORKER_SHIM"})
love.graphics={present=love.filesystem.getInfo}

-- The fs service chain in its boot order; each module sets the globals
-- the next one asserts. These modules report failures as RETURN STRINGS
-- (their main-state protocol), so each step's marker is checked and the
-- return is logged verbatim for the breadcrumb trail.
local FS_MARKERS={
    ["payloads/fs/ipc_packet.lua"]=nil,
    ["payloads/fs/path_packet.lua"]=nil,
    ["payloads/fs/domain_packet.lua"]=nil,
    ["payloads/fs/service_prepare.lua"]="SERVICE PREPARED",
    ["payloads/fs/service_open.lua"]="OPENED owned",
    ["payloads/fs/service_init.lua"]="FS ROOT INITIALIZED",
    ["payloads/fs/svc.lua"]="SVC READY",
    ["payloads/fs/race/lib/savefs.lua"]=nil,
}
local function loadfs(filekey)
    local src=assert(mods[filekey],"missing fs module "..filekey)
    local chunk=assert(loadstring(src,"@worker/"..filekey))
    local result=chunk()
    if type(result)=="string" then log("fs "..filekey..": "..result) end
    local marker=FS_MARKERS[filekey]
    if marker then
        assert(type(result)=="string" and result:find(marker,1,true),
            "fs module "..filekey.." failed: "..tostring(result))
    end
    return result
end
loadfs("payloads/fs/ipc_packet.lua")
loadfs("payloads/fs/path_packet.lua")
loadfs("payloads/fs/domain_packet.lua")
loadfs("payloads/fs/service_prepare.lua")
loadfs("payloads/fs/service_open.lua")
loadfs("payloads/fs/service_init.lua")
loadfs("payloads/fs/svc.lua")
local savefs=loadfs("payloads/fs/race/lib/savefs.lua")
assert(type(savefs)=="table" and type(savefs.open)=="function",
       "savefs module did not load")
-- IPC breadcrumbs: every savefs phase lands in the worker status channel,
-- so a hang names the exact call it died in.
rawset(_G,"__SAVEFS_LOG",function(phase) log("fsio "..phase) end)
log("phase:fs-chain-loaded")

local victim=love.filesystem.getInfo
local call=ffi_call.gp_invoke
-- Bridge sanity: the ARM generic timer, read twice through this VM's own
-- bridge, must return nonzero strictly increasing values (byte-gated).
local TICK_OFF,TICK_HEX=1274432,"20e03bd5c0035fd6"
-- Real 10ms sleeps: the SDK SleepThread wrapper (byte-gated), so this
-- worker does not busy-spin between steps (love.timer is unavailable in
-- worker states on this port).
local SLEEP_OFF,SLEEP_HEX=1274112,"b0cf1214"
do
    local function hexat(off,n)
        local p=ffi.cast("const uint8_t*",ffi.cast("uintptr_t",SDK+off))
        local t={}
        for i=0,n-1 do t[#t+1]=("%02x"):format(tonumber(p[i])) end
        return table.concat(t)
    end
    assert(hexat(TICK_OFF,8)==TICK_HEX,"tick gadget mismatch")
    assert(hexat(SLEEP_OFF,4)==SLEEP_HEX,"sleep gadget mismatch")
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

-- Account-save mounts: cmd51 clones for every configured non-current
-- uid. TargetLocked means the SDK already has that save mounted, i.e. it
-- IS the current user - the FTP root already shows it.
local mounts={}
for _,uid in ipairs(MOUNT_UIDS) do
    local backend,why=savefs.open(uid)
    if backend then
        mounts[#mounts+1]={prefix="save/account/"..uid,fs=backend}
        log("mount save/account/"..uid)
    elseif why=="mounted" then
        log("skip "..uid.." (current user: the root view)")
    else
        log("skip "..uid.." ("..tostring(why)..")")
    end
end

-- Startup self-test: the exact query that hung in earlier FTP-worker
-- runs, executed BEFORE the FTP server exists. Breadcrumbs via savefs's
-- __SAVEFS_LOG (already wired) land in the status channel.
if mounts[1] then
    log("selftest: type .lovegame on mount 1")
    local ok,etype=pcall(function() return mounts[1].fs.getEntryType(".lovegame") end)
    log("selftest: ok="..tostring(ok).." etype="..tostring(etype))
    if not ok or etype==nil then
        -- fail CLEAN: never leak the mount handles like the earlier
        -- assert-death did
        for i,mount in ipairs(mounts) do
            pcall(function() mount.fs.close() end)
        end
        fatal("selftest failed; mounts closed; see fsio breadcrumbs")
        return
    end
end

-- Socket adapter: the process-global nifm/bsd:u state was initialized on
-- the main thread; raw socket operations run here (thread affinity is
-- hardware-proven for bind/listen/accept/recv/send).
local adapter=socket.new(ffi,victim,info,call)
adapter.initialized=true
local ok_ip,why_ip=adapter:refresh_ip()
if not ok_ip or not adapter.ip then fatal("no IP: "..tostring(why_ip)) return end
log("ip "..tostring(adapter.ip))
local control,why=adapter:listener(CONTROL_PORT,4)
if not control then fatal("control listener: "..tostring(why)) return end
local pasv,why2=adapter:listener(PASV_PORT,4)
if not pasv then
    adapter:close(control)
    fatal("pasv listener: "..tostring(why2)) return
end
log(("listeners control=%d pasv=%d (worker-thread bind)"):format(control,pasv))

local io=adapter:transport()
local clock=os.clock
local server=ftp_server.new(io,love.filesystem,control,pasv,
    adapter.ip,PASV_PORT,clock,
    function(kind,detail) log("ftp "..tostring(kind).." "..tostring(detail)) end,
    {mounts=mounts})
log("READY worker ftp on control "..CONTROL_PORT.." (PASV "..PASV_PORT..", "
    ..#mounts.." account mounts)")
local steps=0
while true do
    if ctl:peek()=="stop" then ctl:pop() break end
    server:step()
    steps=steps+1
    if steps%200==0 then
        local r1=call(ffi,victim,info,SDK+SLEEP_OFF,{10*1000*1000})
        if not r1 then fatal("sleep dispatch failed") return end
    end
end
server:close_all("worker stop")
for _,mount in ipairs(mounts) do
    local ok3,err3=pcall(function() return mount.fs.close() end)
    log("unmount "..mount.prefix.." "..tostring(ok3 and "ok" or err3))
end
pcall(function() io.close(control) end)
pcall(function() io.close(pasv) end)
log("STOPPED")
'''


def main() -> None:
    ftp_src = (ROOT / "src/bl/ftp.lua").read_text()
    server_src = (ROOT / "src/bl/ftp_server.lua").read_text()
    assert "]==]" not in ftp_src, "ftp.lua grew a long-bracket terminator"
    assert "]==]" not in server_src, "ftp_server.lua grew a long-bracket terminator"
    fs_mods = []
    for rel in FS_SERVICE_MODULES:
        src = (FS_RACE / rel).read_text()
        assert "]==]" not in src, f"{rel} grew a long-bracket terminator"
        fs_mods.append((rel, src))

    fs_table = "local FS_SRC={"
    fs_table += ",".join(f"[{i!r}]=[==[{src}]==]"
                         for i, (_, src) in enumerate(fs_mods))
    fs_table += "}"
    push_lines = "\n".join(
        f'ctl:push("module") ctl:push("{rel}") ctl:push(FS_SRC[{i!r}])'
        for i, (rel, _) in enumerate(fs_mods))

    out = (TEMPLATE
           .replace("__FTP_SOURCE__", ftp_src)
           .replace("__FTP_SERVER_SOURCE__", server_src)
           .replace("__FS_SOURCES__", fs_table)
           .replace("__FS_MODULE_PUSH__", push_lines)
           .replace("__WORKER_SOURCE__", WORKER))
    (ROOT / "payloads/ftp_thread.lua").write_text(out)
    print(f"wrote payloads/ftp_thread.lua ({len(out)} bytes)")


if __name__ == "__main__":
    main()
