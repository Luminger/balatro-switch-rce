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

-- The two SelfController vtable entries, as the applet service sees them.
-- Both take the controller pointer, so both are called with a self argument
-- even though the console backend ignores it. A Result is an integer; the
-- nil form is this module's own refusal, with the reason beside it.
---@class launcher.awake.backend
---@field set fun(self: any, value: boolean): integer?, string? Result, or nil and a reason
---@field get fun(self: any): integer?, boolean|string? Result plus the bit, or nil and a reason

-- The console backend for an image whose profile declares the entry point.
---@param launcher table? the launcher table, read for its resolved image
---@return launcher.awake.backend? backend
---@return string? reason
function M.native_backend(launcher)
    local info=launcher and launcher.info
    -- The profile naming the entry point IS the capability check; an equality
    -- test on some unrelated gadget address only looked like one.
    local getter_rva=info and info.off and info.off.auto_sleep_getter
    if not (info and info.sdk_base and getter_rva) then
        return nil,'this image declares no auto_sleep_getter offset'
    end
    local gated,gate_why=offsets.verify(ffi,info,'auto_sleep_getter')
    if not gated then return nil,gate_why end
    local declare=love.ffi and love.ffi.declare
    if type(declare)~='function' then return nil,'native FFI unavailable' end
    local getter=declare('void *',{},info.sdk_base+getter_rva)
    -- Re-read per call: the applet may hand back a different controller
    -- after a suspend, so neither the pointer nor its vtable is cached.
    ---@return any? controller the SelfController pointer
    ---@return any slots the uintptr_t* vtable, or the reason when there is none
    local function controller()
        local p=getter()
        if p==nil or p==ffi.NULL then return nil,'no SelfController' end
        local vptr=ffi.cast('uintptr_t*',p)[0]
        if vptr==0 then return nil,'SelfController has no vtable' end
        local slots=ffi.cast('uintptr_t*',vptr)
        return p,slots
    end
    return {
        ---@param _ any the controller, which this backend reads itself
        ---@param value boolean
        ---@return integer? result SetAutoSleepDisabled Result
        ---@return string? reason
        set=function(_,value)
            local p,slots=controller()
            if not p then return nil,slots end
            local address=tonumber(slots[SET_SLOT])
            if not address or address==0 then return nil,'SetAutoSleepDisabled slot missing' end
            local fn=declare('uint32_t',{'void *','uint8_t'},address)
            return tonumber(fn(p,value and 1 or 0))
        end,
        ---@return integer? result IsAutoSleepDisabled Result
        ---@return boolean|string? disabled true when the bit is set, or the reason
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

-- One owned AutoSleepDisabled section.
---@class launcher.awake.section
---@field held boolean whether this section currently holds the bit
---@field backend launcher.awake.backend

-- Open a section over an injected backend, or over the console's own.
---@param launcher table? the launcher table, read for its resolved image
---@param backend launcher.awake.backend? injected backend; the console's is built when absent
---@return launcher.awake.section? section
---@return string? reason
function M.new(launcher,backend)
    local reason
    if not backend then backend,reason=M.native_backend(launcher) end
    if not backend then return nil,reason end
    local self={held=false,backend=backend}
    -- A backend may answer with its own failure form - nil plus a reason -
    -- and that reason is the only thing that says WHY. Formatting the
    -- missing Result as 0x0 replaced it with a fabricated success code,
    -- which is the one thing a caller must not be told.
    ---@param what string the call being reported
    ---@param rc integer? the Result the backend returned, if any
    ---@param detail any the backend's own reason, if it gave one
    ---@return string reason
    local function refusal(what,rc,detail)
        if rc==nil then
            return ("%s: %s"):format(what,detail and tostring(detail)
                or "backend reported no Result")
        end
        return ("%s Result %#x"):format(what,rc)
    end
    -- Ask the applet what the bit currently is, whoever set it.
    ---@return boolean? disabled
    ---@return string? reason
    function self:query()
        local ok,rc,value=pcall(self.backend.get,self.backend)
        if not ok then return nil,tostring(rc) end
        if rc~=0 then return nil,refusal('IsAutoSleepDisabled',rc,value) end
        return value==true
    end
    ---@return boolean? ok
    ---@return string? reason
    function self:enable()
        if self.held then return self:query() end
        -- Respect a section owned by the title or another library: do not
        -- clear somebody else's AutoSleepDisabled bit on our own shutdown.
        local prior,why=self:query()
        if prior==nil then return nil,why end
        if prior then return true end
        local ok,rc,detail=pcall(self.backend.set,self.backend,true)
        if not ok then return nil,tostring(rc) end
        if rc~=0 then return nil,refusal('SetAutoSleepDisabled(true)',rc,detail) end
        self.held=true
        local state,why=self:query()
        if state~=true then
            self:disable()
            return nil,why or 'applet did not retain AutoSleepDisabled=true'
        end
        return true
    end
    ---@return boolean? ok
    ---@return string? reason
    function self:disable()
        if not self.held then return true end
        local ok,rc,detail=pcall(self.backend.set,self.backend,false)
        if not ok then return nil,tostring(rc) end
        if rc~=0 then return nil,refusal('SetAutoSleepDisabled(false)',rc,detail) end
        self.held=false
        return true
    end
    -- Re-assert the section after a suspend. false means we hold nothing.
    ---@return boolean? ok
    ---@return string? reason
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
