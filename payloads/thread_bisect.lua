-- One-shot bisect: which native-call form works inside a love.thread worker?
--   phase A: jffi.call1  - the simple thunk->launder dispatch that was
--             hardware-proven in a worker on 2026-11-02 (RNG experiment).
--   phase B: ffi_call.gp_invoke - the full fiber-switch chain; works on the
--             main thread, HUNG the worker in the rpc_thread experiment
--             (bl_log breadcrumb: phase:modules-loaded, then silence).
-- Every phase is mirrored into bl_log from the main state as it arrives, so
-- the last completed phase survives even a hard crash.
-- No sockets, no FS writes, main RPC untouched.
local stamp=require("bl.stamp")
local log=require("bl.log")
assert(BL and BL.state=="serving" and BL.info and BL.info.sdk_base
       and BL.info.off and BL.info.off.launder,"launcher not serving/resolved")
assert(stamp.compute(),"launcher changed")
assert(not rawget(_G,"__BL_RPC_BISECT"),"bisect already run this process")
assert(love.thread and love.thread.newThread and love.thread.getChannel,
       "love.thread unavailable")

local SRC={}
for _,name in ipairs({"bl/jffi.lua","bl/ffi_call.lua"}) do
    local s=love.filesystem.read(name)
    assert(type(s)=="string" and #s>0,"cannot read "..name)
    SRC[name]=s
end
local parts={}
for k,v in pairs(BL.info.off) do
    assert(type(v)=="number","non-numeric offset: "..tostring(k))
    parts[#parts+1]=("[%q]=%d"):format(k,v)
end
local OFF_SRC="return {"..table.concat(parts,",").."}"

local WORKER=[==[
-- Worker-side bridge bisect. Channels by name (this port's Thread:start
-- passes no varargs). Never writes the save.
local ctl=love.thread.getChannel("blrpcb_ctl")
local status=love.thread.getChannel("blrpcb_status")
local function log(m) status:push(tostring(m)) end
local mods,SDK,OFF_SRC={},nil,nil
while true do
    local m=ctl:pop()
    if m=="go" then break
    elseif m=="module" then local n=ctl:pop() mods[n]=ctl:pop()
    elseif m=="sdk_base" then SDK=ctl:pop()
    elseif m=="off" then OFF_SRC=ctl:pop()
    else log("cfg-ignore "..tostring(m)) end
end
if not (SDK and OFF_SRC) then log("FATAL incomplete config") return end
package.loaded["bl.log"]={log=function()end,phase=function()end,try=function()end}
if bit and package.loaded["bit"]==nil then package.loaded["bit"]=bit end
local function loadmod(filekey,reqname)
    local chunk=assert(loadstring(assert(mods[filekey]),"@worker/"..filekey))
    local mod=assert(chunk())
    package.loaded[reqname]=mod
    return mod
end
local jffi=loadmod("bl/jffi.lua","bl.jffi")
local ffi_call=loadmod("bl/ffi_call.lua","bl.ffi_call")
log("phase:modules-loaded")

local ffiok,ffi=pcall(require,"ffi")
assert(ffiok and type(ffi)=="table" and ffi.cast,"no ffi module in worker state")
local victim=love.filesystem.getInfo
assert(type(victim)=="function","no worker victim function")
local info={sdk_base=SDK,off=assert(loadstring(OFF_SRC,"@worker/off"))()}

-- The ARM generic timer: pure, side-effect-free, byte-gated to 1.0.1o.
local TICK_OFF,TICK_HEX=1274432,"20e03bd5c0035fd6"
do
    local p=ffi.cast("const uint8_t*",ffi.cast("uintptr_t",SDK+TICK_OFF))
    local hex={}
    for i=0,7 do hex[#hex+1]=("%02x"):format(tonumber(p[i])) end
    assert(table.concat(hex)==TICK_HEX,"tick gadget mismatch")
end

log("phase:A-begin (jffi.call1, worker-proven form)")
local ctrl=jffi.ctrl(ffi,0x200)
local okA,whyA=jffi.call1(ffi,victim,info,ctrl,SDK+TICK_OFF,0)
log("phase:A-end ok="..tostring(okA).." why="..tostring(whyA))

log("phase:B-begin (ffi_call.gp_invoke, fiber-switch chain)")
local okB=ffi_call.gp_invoke(ffi,victim,info,SDK+TICK_OFF,{})
log("phase:B-end raw="..tostring(okB and tonumber(okB.raw)))

log("BISECT-DONE A="..tostring(okA~=nil).." B="..tostring(okB~=nil))
]==]

local ctl=love.thread.getChannel("blrpcb_ctl")
local status=love.thread.getChannel("blrpcb_status")
while ctl:peek() do ctl:pop() end
while status:peek() do status:pop() end
ctl:push("module") ctl:push("bl/jffi.lua") ctl:push(SRC["bl/jffi.lua"])
ctl:push("module") ctl:push("bl/ffi_call.lua") ctl:push(SRC["bl/ffi_call.lua"])
ctl:push("sdk_base") ctl:push(BL.info.sdk_base)
ctl:push("off") ctl:push(OFF_SRC)
ctl:push("go")

local filedata=love.filesystem.newFileData(WORKER,"thread_bisect_worker.lua")
local ok,t=pcall(love.thread.newThread,filedata)
if not (ok and t) then ok,t=pcall(love.thread.newThread,WORKER) end
assert(ok and t,"newThread failed: "..tostring(t))
_G.__BL_RPC_BISECT={thread=t}
t:start()
local deadline=love.timer.getTime()+4
local lines={}
while love.timer.getTime()<deadline do
    local done=false
    while true do
        local ok2,m=pcall(function() return status:peek() end)
        if not ok2 or m==nil then break end
        status:pop()
        m=tostring(m)
        lines[#lines+1]=m
        log.log("[RPCB] "..m)
        if m:find("BISECT-DONE",1,true) or m:find("FATAL",1,true) then done=true end
    end
    if done then break end
    love.timer.sleep(0.05)
end
if #lines==0 then lines[1]="(no worker messages; hung or crashed)" end
return table.concat(lines,"\n")
