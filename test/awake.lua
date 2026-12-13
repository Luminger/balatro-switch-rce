---@param T table test harness
---@param H table test host
---@return nil
return function(T,H)
    local check=T.check
    local awake=require('launcher.awake')
    local state,calls=false,{}
    local backend={
        ---@param _ any unused backend receiver
        ---@param value boolean requested state
        ---@return integer result code
        set=function(_,value)
            calls[#calls+1]='set:'..tostring(value)
            state=value
            return 0
        end,
        ---@return integer result code
        ---@return boolean state
        get=function()
            calls[#calls+1]='get'
            return 0,state
        end,
    }
    local a=awake.new(nil,backend)
    check('auto-sleep initially not held',a.held==false and a:query()==false)
    check('enabling reads the applet state back',a:enable()==true and a.held
          and state==true and calls[#calls]=='get')
    local n=#calls
    check('second enable does not nest the applet section',a:enable()==true
          and #calls==n+1 and calls[#calls]=='get')
    state=false -- simulate the applet clearing its state during suspend
    check('focus resume restores a lost auto-sleep bit',a:on_resume()==true
          and a.held and state==true)
    check('disabling releases once',a:disable()==true and not a.held
          and state==false)
    n=#calls
    check('second disable is idempotent',a:disable()==true and #calls==n)
    check('inactive resume does not acquire',a:on_resume()==false and #calls==n)
    local other_enabled=true
    ---@param _ any unused backend receiver
    ---@param value boolean requested state
    ---@return integer result code
    local shared=awake.new(nil,{set=function(_,value)other_enabled=value;return 0 end,
                                ---@return integer result code
                                ---@return boolean state
                                get=function()return 0,other_enabled end})
    check('preexisting auto-sleep section is never released by us',
          shared:enable()==true and shared.held==false
          and shared:disable()==true and other_enabled==true)

    ---@return integer result code
    local bad=awake.new(nil,{set=function() return 0xe07b end,
                             ---@return integer result code
                             ---@return boolean state
                             get=function() return 0,false end})
    local ok,reason=bad:enable()
    check('failed IPC never marks the section held',ok==nil and not bad.held
          and reason:find('0xe07b',1,true))
    ---@return integer result code
    local inert=awake.new(nil,{set=function() return 0 end,
                               ---@return integer result code
                               ---@return boolean state
                               get=function() return 0,false end})
    local stored,why=inert:enable()
    check('missing readback releases the section',stored==nil and not inert.held
          and why:find('did not retain',1,true))
    ---@return integer result code
    local query_fail=awake.new(nil,{set=function() return 0 end,
                                    ---@return integer result code
                                    ---@return boolean state
                                    get=function() return 0xf07b,false end})
    local q,e=query_fail:enable()
    check('query error releases the section',q==nil and not query_fail.held
          and e:find('0xf07b',1,true))

    -- The capability is the profile declaring the entry point. An image that
    -- does not name it must be refused before any image byte is read, which
    -- is what makes this safe to ask on an unknown title.
    do
        local registry=require('launcher.offsets')
        check('1.0.1o declares the auto-sleep getter',
              registry.by_id('balatro-1.0.1o').sdk.auto_sleep_getter~=nil)
        check('1.0.1f declares none',
              registry.by_id('balatro-1.0.1f').sdk.auto_sleep_getter==nil)
        local b,why=awake.native_backend({info={sdk_base=0x10000000,
            off=registry.by_id('balatro-1.0.1f').sdk}})
        check('an image without the getter is refused, unread',
              b==nil and tostring(why):find('declares no',1,true)~=nil)
        local b2,why2=awake.native_backend({info={sdk_base=0x10000000,off={}}})
        check('and so is an image with no offsets at all',
              b2==nil and tostring(why2):find('declares no',1,true)~=nil)
    end

    -- Wire the app lifecycle through the hooks without invoking any native
    -- code or asking LÖVE to restart the Lua state.
    H.install();H.reset_modules()
    local info={sdk_base=0x10000000,off=require("launcher.offsets").by_id("balatro-1.0.1f").sdk}
    ---@return string version
    package.loaded['launcher.resolve']={version=function()return 'test' end,
        ---@return table image
        resolve=function()return info end}
    local enabled,disabled,resumed=0,0,0
    ---@return table guard
    package.loaded['launcher.awake']={new=function() return {
        ---@return boolean enabled
        enable=function() enabled=enabled+1;return true end,
        ---@return boolean disabled
        disable=function() disabled=disabled+1;return true end,
        ---@return boolean restored
        on_resume=function() resumed=resumed+1;return true end,
    } end}
    ---@return table socket
    package.loaded['launcher.socket']={new=function() return {
        ---@return boolean initialized
        ip='127.0.0.1',
        initialize=function()return true end,
        ---@param _ any socket receiver
        ---@param port integer listener port
        ---@return integer listener
        listener=function(_,port)return port end,
        ---@return integer result code
        close=function()return 0 end,
        ---@return table transport
        transport=function()return {} end,
    }end}
    -- Both services run only in worker VMs; fake the hosts so booting the
    -- app here never attempts a native call against the stub base.
    ---@return table host
    local function worker_host_stub()
        return {kind='worker',stopped=false,timer_hz=31250000,
                requests={},replies={},lock={party='main'}}
    end
    package.loaded['launcher.rpc_host']={CTL_CHANNEL='rc',STATUS_CHANNEL='rs',
        ---@return table host
        start_worker=function() return worker_host_stub() end,
        ---@param h table
        ---@return nil
        stop=function(h) h.stopped=true end,
        ---@return integer drained
        drain_status=function() return 0 end}
    package.loaded['launcher.ftp_host']={CTL_CHANNEL='fc',STATUS_CHANNEL='fs',
        ---@return table host
        start_worker=function() return worker_host_stub() end,
        ---@param h table
        ---@return nil
        stop=function(h) h.stopped=true end,
        ---@return integer drained
        drain_status=function() return 0 end}
    package.loaded['launcher.worker_host']={
        ---@param h table
        ---@return boolean confirmed
        stopped=function(h) return h.stopped==true end}
    package.loaded['launcher.eval_bridge']={
        ---@return integer served
        serve=function() return 0 end}
    package.loaded['launcher.locked_filesystem']={
        ---@param fs table
        ---@return table wrapped
        wrap=function(fs) return fs end}
    -- The stage committer walks the real mount table off the resolved
    -- sdk_base; this test uses a stub base, so stub the walk.
    package.loaded['launcher.wallclock']={
        ---@return nil
        ---@return string reason
        bind=function() return nil,"no SDK clock in this test" end}
    package.loaded['launcher.save_commit']={
        ---@return nil
        ---@return string reason
        find_save_accessor=function() return nil,"no mount table in this test" end}
    local app=require('launcher.app').boot()
    ---@return nil
    function love.update()end
    ---@return nil
    function love.draw()end
    for _=1,3 do love.update(1/60);love.draw() end
    check('app enables auto-sleep guard after image resolution',
          app.state=='serving' and enabled==1 and disabled==0)
    love.focus(false);love.focus(true)
    check('focus transition releases then restores the guard',
          enabled==2 and disabled==1)
    love.update(1/60)
    check('wake recovery rechecks applet state once',resumed==1)
    love.quit()
    check('normal quit releases the guard',disabled==2)
end
