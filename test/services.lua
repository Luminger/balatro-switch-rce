-- launcher.services: the service wiring shared by the main thread and workers.
--
-- These checks exist because the worker code paths cannot be exercised
-- offline any other way. Every dependency is injected, so the whole module
-- runs here against fakes: a worker that uses it is covered by the same
-- assertions as main, and only the thread spawn stays hardware-only.
--
-- The canvas episode is the reason this matters: three defects that the
-- harness could not see shipped to hardware because the code under test
-- was reachable only on the device.
---@param T table|{check: fun(string, any, any?): nil}
---@param H table
---@return nil
return function(T, H)
    local services = require("launcher.services")

    -- A socket adapter stand-in that records every listener and close.
    ---@param fail_on integer?
    ---@return table
    local function fake_socket(fail_on)
        local mod = {}
        ---@param ffi table
        ---@param victim function
        ---@param info table
        ---@param dispatch table?
        ---@return table
        function mod.new(ffi, victim, info, dispatch)
            local self = {ffi=ffi, victim=victim, info=info, dispatch=dispatch,
                          initialized=false, ip=nil,
                          opened={}, closed={}, next_fd=10}
            ---@param port integer
            ---@param backlog integer?
            ---@return integer?, string?
            function self:listener(port, backlog)
                if fail_on and port == fail_on then return nil, "EADDRINUSE" end
                local fd = self.next_fd
                self.next_fd = self.next_fd + 1
                self.opened[#self.opened+1] = {fd=fd, port=port, backlog=backlog}
                return fd
            end
            ---@param fd integer
            ---@return nil
            function self:close(fd) self.closed[#self.closed+1] = fd end
            ---@return table
            function self:transport() return {kind="transport"} end
            return self
        end
        return mod
    end

    ---@param sockmod table
    ---@return table
    local function deps(sockmod)
        return {socket=sockmod, ffi={},
                ---@return nil
                victim=function() end,
                info={sdk_base=0x1000, off={socket=1}}}
    end

    T.check("standard ports are the real ones, not worker alternates",
            services.PORTS.rpc==9026 and services.PORTS.ftp==5000
            and services.PORTS.pasv==5001)

    -- Adapter construction passes dependencies straight through.
    do
        local mod = fake_socket()
        local d = deps(mod)
        local a = services.adapter(d)
        T.check("adapter forwards ffi, victim and info",
                a.ffi==d.ffi and a.victim==d.victim and a.info==d.info)
        T.check("adapter defaults to uninitialized on the main thread",
                a.initialized==false)
    end

    -- A worker adopts the process-global network state rather than
    -- re-initializing it: nifm/bsd:u init runs once per PROCESS.
    do
        local mod = fake_socket()
        local d = deps(mod)
        d.initialized, d.ip = true, "10.0.0.5"
        local a = services.adapter(d)
        T.check("worker adapter adopts initialized network state",
                a.initialized==true and a.ip=="10.0.0.5")
    end

    T.check("adapter refuses a missing socket module",
            not pcall(services.adapter, {ffi={},
                ---@return nil
                victim=function() end, info={}}))
    T.check("adapter refuses a missing victim",
            not pcall(services.adapter, {socket=fake_socket(), ffi={}, info={}}))

    -- Binding is all-or-nothing. A partial bind would leak listeners, and a
    -- leaked listener holds its port until the process truly restarts.
    do
        local a = services.adapter(deps(fake_socket()))
        local fds, order = services.bind(a, {{name="rpc", port=9026},
                                             {name="ftp", port=5000},
                                             {name="pasv", port=5001}})
        T.check("bind returns a listener per spec",
                fds and fds.rpc and fds.ftp and fds.pasv and #order==3)
        T.check("bind opened exactly the requested ports",
                a.opened[1].port==9026 and a.opened[2].port==5000
                and a.opened[3].port==5001)
        T.check("a successful bind closes nothing", #a.closed==0)
    end

    do
        local a = services.adapter(deps(fake_socket(5001)))
        local fds, why = services.bind(a, {{name="rpc", port=9026},
                                           {name="ftp", port=5000},
                                           {name="pasv", port=5001}})
        T.check("a failed bind reports which listener failed",
                fds==nil and tostring(why):find("pasv",1,true)~=nil)
        T.check("a failed bind closes every listener it opened",
                #a.closed==2)
        T.check("rollback closes in reverse order",
                a.closed[1]==a.opened[2].fd and a.closed[2]==a.opened[1].fd)
    end

    -- Teardown runs when something already went wrong: it must never raise.
    do
        local a = services.adapter(deps(fake_socket()))
        local _, order = services.bind(a, {{name="rpc", port=9026}})
        services.unbind(a, order)
        T.check("unbind closes the bound set", #a.closed==1)
        local ok = pcall(services.unbind, a, order)
        T.check("unbind is safe to call twice", ok)
        T.check("unbind tolerates a nil set", pcall(services.unbind, a, nil))
        T.check("unbind tolerates a nil adapter", pcall(services.unbind, nil, order))
        local raising = {
            ---@return nil
            close=function() error("close exploded") end}
        T.check("unbind survives a raising close",
                pcall(services.unbind, raising, {1,2}))
    end

    -- Server construction: options are environment-specific and must reach
    -- the module unchanged, because a worker supplies different ones
    -- (os.clock instead of love.timer, a channel sink instead of the log).
    do
        local captured
        local rpcmod = {
            ---@param io table
            ---@param listener integer
            ---@param opts table
            ---@return table
            new=function(io, listener, opts)
            captured = {io=io, listener=listener, opts=opts}
            return {kind="rpc"}
        end}
        ---@return number
        local clock = function() return 7 end
        ---@return nil
        local env = function() end
        local server = services.rpc({io={kind="t"}, rpc=rpcmod}, 42,
            {clock=clock, idle_timeout=30, max_clients=2, eval_env=env,
             eval_quota=123, dispatch={
                 ---@return nil
                 attest=function() end}})
        T.check("rpc server is constructed on the given listener",
                server.kind=="rpc" and captured.listener==42)
        T.check("rpc options cross unchanged",
                captured.opts.clock==clock and captured.opts.idle_timeout==30
                and captured.opts.max_clients==2 and captured.opts.eval_env==env
                and captured.opts.eval_quota==123
                and captured.opts.dispatch.attest~=nil)
        -- Options are passed through whole. An explicit copy list dropped
        -- eval_target and eval_forward when they were added, so a worker
        -- server reported itself as main-hosted and refused to forward -
        -- a silent wrong answer rather than an error.
        ---@return nil
        local fwd = function() end
        services.rpc({io={}, rpc=rpcmod}, 1,
                     {eval_target="worker", eval_forward=fwd, future_option=7})
        T.check("worker eval options are not dropped",
                captured.opts.eval_target=="worker"
                and captured.opts.eval_forward==fwd)
        T.check("an option this module has never heard of still arrives",
                captured.opts.future_option==7)
        T.check("rpc refuses a missing listener",
                not pcall(services.rpc, {io={}, rpc=rpcmod}, nil, {}))
        T.check("rpc refuses a missing transport",
                not pcall(services.rpc, {rpc=rpcmod}, 42, {}))
    end

    do
        local captured
        local ftpmod = {
            ---@param io table
            ---@param fs table
            ---@param control integer
            ---@param passive integer
            ---@param ip string
            ---@param port integer
            ---@param clock function?
            ---@param on_event function?
            ---@param sopts table?
            ---@return table
            new=function(io, fs, control, passive, ip, port, clock, on_event, sopts)
            captured = {io=io, fs=fs, control=control, passive=passive, ip=ip,
                        port=port, clock=clock, on_event=on_event, sopts=sopts}
            return {kind="ftp"}
        end}
        local d = {io={kind="t"}, fs={kind="fs"}, ftp=ftpmod}
        local server = services.ftp(d, {ftp=11, pasv=12},
                                    {ip="10.0.0.5", passive_port=5001})
        T.check("ftp server gets both listeners and the advertised ip",
                server.kind=="ftp" and captured.control==11
                and captured.passive==12 and captured.ip=="10.0.0.5"
                and captured.port==5001)
        -- The launcher ships the mount ROUTER, never a save-mount backend:
        -- account mounts are injected at runtime by the research side.
        T.check("ftp boots with no mounts by default", captured.sopts==nil)

        local mounts = {["save/account/x"]={}}
        services.ftp(d, {ftp=11, pasv=12}, {ip="1.2.3.4", mounts=mounts})
        T.check("injected mounts reach the server", captured.sopts.mounts==mounts)
        T.check("passive port defaults to the standard one",
                captured.port==services.PORTS.pasv)
        T.check("ftp refuses a missing control listener",
                not pcall(services.ftp, d, {pasv=12}, {ip="1.2.3.4"}))
        T.check("ftp refuses a missing advertised ip",
                not pcall(services.ftp, d, {ftp=11, pasv=12}, {}))
        T.check("ftp refuses a missing filesystem",
                not pcall(services.ftp, {io={}, ftp=ftpmod}, {ftp=11,pasv=12},
                          {ip="1.2.3.4"}))
    end

    -- close_server spans both kinds: ftp owns sessions (close_all), rpc
    -- owns one client (close).
    do
        local closed
        services.close_server({
            ---@param self table
            ---@param why string
            ---@return nil
            close_all=function(self, why) closed="all:"..why end,
                               ---@return nil
                               close=function() closed="wrong" end}, "bye")
        T.check("an ftp server is closed through close_all", closed=="all:bye")
        services.close_server({
            ---@param self table
            ---@param why string
            ---@return nil
            close=function(self, why) closed="one:"..why end}, "bye")
        T.check("an rpc server is closed through close", closed=="one:bye")
        T.check("closing nil is a no-op", pcall(services.close_server, nil))
        T.check("close_server survives a raising server",
                pcall(services.close_server, {
                    ---@return nil
                    close=function() error("boom") end}))
        closed=nil
        services.close_server({
            ---@param self table
            ---@param why string
            ---@return nil
            close=function(self, why) closed=why end})
        T.check("close_server supplies a default reason", closed=="server stopped")
    end
end
