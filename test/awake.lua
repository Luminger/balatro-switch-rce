return function(T,H)
    local check=T.check
    local awake=require('launcher.awake')
    local state,calls=false,{}
    local backend={
        set=function(_,value)
            calls[#calls+1]='set:'..tostring(value)
            state=value
            return 0
        end,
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
    local shared=awake.new(nil,{set=function(_,value)other_enabled=value;return 0 end,
                                get=function()return 0,other_enabled end})
    check('preexisting auto-sleep section is never released by us',
          shared:enable()==true and shared.held==false
          and shared:disable()==true and other_enabled==true)

    local bad=awake.new(nil,{set=function() return 0xe07b end,
                             get=function() return 0,false end})
    local ok,reason=bad:enable()
    check('failed IPC never marks the section held',ok==nil and not bad.held
          and reason:find('0xe07b',1,true))
    local inert=awake.new(nil,{set=function() return 0 end,
                               get=function() return 0,false end})
    local stored,why=inert:enable()
    check('missing readback releases the section',stored==nil and not inert.held
          and why:find('did not retain',1,true))
    local query_fail=awake.new(nil,{set=function() return 0 end,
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
    package.loaded['launcher.resolve']={version=function()return 'test' end,
        resolve=function()return info end}
    local enabled,disabled,resumed=0,0,0
    package.loaded['launcher.awake']={new=function() return {
        enable=function() enabled=enabled+1;return true end,
        disable=function() disabled=disabled+1;return true end,
        on_resume=function() resumed=resumed+1;return true end,
    } end}
    package.loaded['launcher.socket']={new=function() return {
        ip='127.0.0.1',initialize=function()return true end,
        listener=function(_,port)return port end,close=function()return 0 end,
        transport=function()return {
            accept=function()return nil,'would_block' end,
            recv=function()return nil,'would_block' end,
            send=function()return nil,'would_block' end,
            close=function()return 0 end,
        }end,
    }end}
    local app=require('launcher.app').boot()
    function love.update()end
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
