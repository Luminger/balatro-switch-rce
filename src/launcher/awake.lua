-- Nintendo applet auto-sleep control, for images whose profile declares the
-- GetSelfController entry point (today: Balatro 1.0.1o).
-- The LÖVE display-sleep setting only controls the window/SDL screensaver;
-- Horizon's inactivity dimmer and auto-sleep belong to the applet service.
--
-- SDK BeginAutoSleepDisabledSection (sdk+0x1d6890) calls the SelfController
-- vtable at +0x138 but aborts the title on a nonzero Result. We use that
-- verified vtable entry directly and inspect its Result instead. Its sibling
-- IsAutoSleepDisabled uses +0x140; both slots were measured live on Switch 2:
-- set(1)->Result0/get(1)->Result0/set(0)->Result0/get(0)->Result0.
local ffi = require('ffi')
local offsets = require('launcher.offsets')
local M = {}

local SET_SLOT, GET_SLOT = 0x138/8, 0x140/8

local function code_hex(addr, n)
    local p=ffi.cast('const uint8_t*',ffi.cast('uintptr_t',addr))
    local b={}
    for i=0,n-1 do b[#b+1]=('%02x'):format(tonumber(p[i])) end
    return table.concat(b)
end

function M.native_backend(launcher)
    local info=launcher and launcher.info
    -- The profile naming the entry point IS the capability check; an equality
    -- test on some unrelated gadget address only looked like one.
    local getter_rva=info and info.off and info.off.auto_sleep_getter
    if not (info and info.sdk_base and getter_rva) then
        return nil,'this image declares no auto_sleep_getter offset'
    end
    if not offsets.accepts('auto_sleep_getter',
                           code_hex(info.sdk_base+getter_rva, 8), info) then
        return nil,'GetSelfController code differs; refusing auto-sleep call'
    end
    local declare=love.ffi and love.ffi.declare
    if type(declare)~='function' then return nil,'native FFI unavailable' end
    local getter=declare('void *',{},info.sdk_base+getter_rva)
    local function controller()
        local p=getter()
        if p==nil or p==ffi.NULL then return nil,'no SelfController' end
        local vptr=ffi.cast('uintptr_t*',p)[0]
        if vptr==0 then return nil,'SelfController has no vtable' end
        local slots=ffi.cast('uintptr_t*',vptr)
        return p,slots
    end
    return {
        set=function(_,value)
            local p,slots=controller()
            if not p then return nil,slots end
            local address=tonumber(slots[SET_SLOT])
            if not address or address==0 then return nil,'SetAutoSleepDisabled slot missing' end
            local fn=declare('uint32_t',{'void *','uint8_t'},address)
            return tonumber(fn(p,value and 1 or 0))
        end,
        get=function()
            local p,slots=controller()
            if not p then return nil,slots end
            local address=tonumber(slots[GET_SLOT])
            if not address or address==0 then return nil,'IsAutoSleepDisabled slot missing' end
            local fn=declare('uint32_t',{'void *','uint8_t *'},address)
            local out=ffi.new('uint8_t[1]',0xff)
            local rc=tonumber(fn(p,out))
            return rc,rc==0 and tonumber(out[0])~=0 or false
        end,
    }
end

function M.new(launcher,backend)
    local reason
    if not backend then backend,reason=M.native_backend(launcher) end
    if not backend then return nil,reason end
    local self={held=false,backend=backend}
    function self:query()
        local ok,rc,value=pcall(self.backend.get,self.backend)
        if not ok then return nil,tostring(rc) end
        if rc~=0 then return nil,('IsAutoSleepDisabled Result %#x'):format(rc or 0) end
        return value==true
    end
    function self:enable()
        if self.held then return self:query() end
        -- Respect a section owned by the title or another library: do not
        -- clear somebody else's AutoSleepDisabled bit on our own shutdown.
        local prior,why=self:query()
        if prior==nil then return nil,why end
        if prior then return true end
        local ok,rc=pcall(self.backend.set,self.backend,true)
        if not ok then return nil,tostring(rc) end
        if rc~=0 then return nil,('SetAutoSleepDisabled(true) Result %#x'):format(rc or 0) end
        self.held=true
        local state,why=self:query()
        if state~=true then
            self:disable()
            return nil,why or 'applet did not retain AutoSleepDisabled=true'
        end
        return true
    end
    function self:disable()
        if not self.held then return true end
        local ok,rc=pcall(self.backend.set,self.backend,false)
        if not ok then return nil,tostring(rc) end
        if rc~=0 then return nil,('SetAutoSleepDisabled(false) Result %#x'):format(rc or 0) end
        self.held=false
        return true
    end
    function self:on_resume()
        if not self.held then return false end
        local state,why=self:query()
        if state==nil then return nil,why end
        if state then return true end
        -- An applet restart/suspend may discard its own bit. We still own
        -- this section, so restore once on resume rather than per frame.
        self.held=false
        return self:enable()
    end
    return self
end

return M
