return function(T,H)
    local check=T.check
    local mod=require('bl.relaunch')
    local calls={}
    local backend={
        launch=function() calls[#calls+1]='cmd12';return 0 end,
    }
    check('OS relaunch calls cmd12 appId zero once',mod.request(nil,backend)==true
          and table.concat(calls,',')=='cmd12')
    local trace=H.files['bl_relaunch_trace.txt'] or ''
    check('durable trace positively records cmd12 call boundaries',
          trace:find('cmd12%-enter') and trace:find('cmd12%-before')
          and trace:find('cmd12%-after | 0'))
    local ok,why=mod.request(nil,{
        launch=function()return 0xe07b end})
    check('nonzero cmd12 Result is reported, not treated as success',
          ok==nil and why:find('0xe07b',1,true))
    ok,why=mod.request(nil,{
        launch=function()error('mock transport error')end})
    check('cmd12 transport exception is contained',ok==nil
          and why:find('mock transport error',1,true))

    H.install();H.reset_modules()
    local info={sdk_base=0x10000000,off=require('bl.offsets')['1.0.1f-FULL'].sdk}
    package.loaded['bl.resolve']={version=function()return 'test' end,
        resolve=function()return info end}
    package.loaded['bl.awake']={new=function()return {
        enable=function()return true end,
        disable=function()return true end,
        on_resume=function()return true end,
    }end}
    package.loaded['bl.socket']={new=function()return {
        ip='192.168.131.152',initialize=function()return true end,
        listener=function(_,port)return port end,
        close=function()return 0 end,
        transport=function()return {
            accept=function()return nil,'would_block' end,
            recv=function()return nil,'would_block' end,
            send=function()return nil,'would_block' end,
            close=function()return 0 end,
        }end,
    }end}
    local requests,quits=0,0
    package.loaded['bl.relaunch']={request=function()
        requests=requests+1;return true
    end,marker=function()return true end}
    love.event.quit=function()quits=quits+1 end
    local app=require('bl.app').boot()
    function love.update()end
    function love.draw()end
    for _=1,3 do love.update(1/60);love.draw() end
    check('title is serving before relaunch request',app.state=='serving')
    check('relaunch refuses without an active RPC evaluation',
          app:scheduleRelaunch():find('refused',1,true)~=nil)
    app.rpc.client={state='reading'}
    app.ftp.sessions[1]={}
    check('relaunch refuses while FTP session is active',
          app:scheduleRelaunch():find('FTP session active',1,true)~=nil)
    app.ftp.sessions[1]=nil
    local queued=app:scheduleRelaunch()
    check('relaunch queues only, without native call',
          queued:find('queued',1,true)~=nil and requests==0 and quits==0)
    app.rpc.client=nil -- simulate a dropped connection before the reply
    love.update(1/60)
    check('lost RPC reply cancels relaunch',requests==0 and quits==0
          and app.relaunch_pending==nil and app.state=='serving')
    app.rpc.client={state='reading'}
    check('second request may be queued after cancellation',
          app:scheduleRelaunch():find('queued',1,true)~=nil)
    app.rpc.client=nil -- after reply sent; exercise the actual event hook
    app.rpc.on_event('disconnect','peer fd=3 reply sent')
    love.update(1/60)
    check('only acknowledged request reaches native path on later frame',
          requests==1 and quits==1 and app.state=='relaunching')
end
