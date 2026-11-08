-- One-shot Horizon application relaunch, NEVER LÖVE's Lua-state restart.
-- The FIRST candidate, IApplicationFunctions cmd120 (RestartProgram),
-- reproducibly displayed the software-error screen on Switch 2. Its durable
-- trace ended at restart-before, with no return to Lua. Do not reuse it.
--
-- This candidate takes a different documented path: nn::oe::
-- RequestToRelaunchApplication() -> IApplicationFunctions cmd12 with
-- ApplicationId=0. Switchbrew/libnx identify zero as the current title.
-- The SDK wrapper aborts on nonzero Result, so call the instruction-verified
-- method directly and check the raw Result. The normal love.event.quit()
-- runs *after* a successful return to terminate the old process.
--
-- DO NOT invoke from an active RPC evaluation. app.lua calls this only AFTER
-- the reply has been sent and the client socket closed on a later frame.
-- This variant returned Result 0 twice on Switch 2 and relaunched the title
-- after the operator selected a user in HOS's profile prompt. It is NOT an
-- unattended restart; cmd120 remains retired.
local ffi=require('ffi')
local M={}
local TRACE='bl_relaunch_trace.txt'

-- Dedicated append-only savedata evidence: bl_phase.txt is overwritten by
-- the next boot, and an RPC acknowledgment is not evidence of an IPC result.
-- Refuse to fire the destructive IPC if the trace cannot be written.
function M.marker(stage,detail)
    local fs=love and love.filesystem
    if not (fs and type(fs.append)=='function') then
        return nil,'savedata append unavailable'
    end
    local line=('%s | %s | %s\n'):format(
        tostring(os.time()),tostring(stage),tostring(detail or ''))
    local ok,wrote,why=pcall(fs.append,TRACE,line)
    if not ok or not wrote then
        return nil,'savedata trace append failed: '..tostring(ok and why or wrote)
    end
    return true
end
local GETTER_RVA=0x5eee50
local GETTER_HEAD='f0290090110245f9'
local CMD_LAUNCH_SLOT=0x38/8
local LAUNCH_THUNK_RVA=0x1ce2b0

local function code_hex(addr,count)
    local p=ffi.cast('const uint8_t*',ffi.cast('uintptr_t',addr))
    local out={}
    for i=0,count-1 do out[#out+1]=('%02x'):format(tonumber(p[i])) end
    return table.concat(out)
end

function M.native_backend(BL)
    local info=BL and BL.info
    if not (info and info.sdk_base and info.off
            and info.off.fiber_capture==0x34db0) then
        return nil,'relaunch API is gated to Balatro 1.0.1o'
    end
    if code_hex(info.sdk_base+GETTER_RVA,8)~=GETTER_HEAD then
        return nil,'GetApplicationFunctions code differs; refusing relaunch'
    end
    local declare=love.ffi and love.ffi.declare
    if type(declare)~='function' then return nil,'native FFI unavailable' end
    local getter=declare('void *',{},info.sdk_base+GETTER_RVA)
    local p=getter()
    if p==nil or p==ffi.NULL then return nil,'no ApplicationFunctions' end
    local vptr=ffi.cast('uintptr_t*',p)[0]
    if vptr==0 then return nil,'ApplicationFunctions has no vtable' end
    local slots=ffi.cast('uintptr_t*',vptr)
    -- The live image's vtable points at these exact SDK thunks. This checks
    -- both the type of the returned object and the per-build method layout.
    if tonumber(slots[CMD_LAUNCH_SLOT])~=info.sdk_base+LAUNCH_THUNK_RVA then
        return nil,'ApplicationFunctions cmd12 vtable differs'
    end
    local launch=declare('uint32_t',{'void *','uint64_t'},
                         tonumber(slots[CMD_LAUNCH_SLOT]))
    return {launch=function()return tonumber(launch(p,0)) end}
end

function M.request(BL,backend)
    local marked,mark_why=M.marker('cmd12-enter',BL and BL.info and BL.info.sdk_base)
    if not marked then return nil,mark_why end
    local why
    if not backend then backend,why=M.native_backend(BL) end
    if not backend then M.marker('cmd12-preflight-reject',why);return nil,why end
    marked,mark_why=M.marker('cmd12-before','ApplicationId=0')
    if not marked then return nil,mark_why end
    local ok,rc=pcall(backend.launch,backend)
    M.marker('cmd12-after',ok and rc or tostring(rc))
    if not ok then return nil,'RequestToRelaunchApplication call failed: '..tostring(rc) end
    if rc~=0 then
        return nil,('RequestToRelaunchApplication Result %#x'):format(rc or 0)
    end
    return true
end

return M
