---@param T table
---@param H table
---@return nil
return function(T,H)
    local check=T.check

    H.files["launcher/app.lua"]="old"
    H.files["main.lua"]="return 1"
    H.files["launcher_log.txt"]="log evidence"
    H.files[".lovegame/x"]="junk"
    local fs=love.filesystem
    local getInfo=fs.getInfo
    ---@param p string
    ---@return table? info
    fs.getInfo=function(p)
        if p=="" or p=="launcher" or p=="workers" or p=="launcher/assets" or p=="payload" then
            return {type="directory",size=0} end
        return getInfo(p)
    end
    local ftp=require("launcher.ftp").new(fs,{ip="192.168.131.151",port=5001})
    check("FTP advertises PASV",ftp:handle("PASV"):find("192,168,131,151,19,137")~=nil)
    check("FTP advertises EPSV",
          ftp:handle("EPSV")=="229 Entering Extended Passive Mode (|||5001|)")
    -- No content allowlist anymore: the log and any save path are writable.
    local _,upload=ftp:handle("STOR /launcher_log.txt")
    check("STOR can overwrite the log",
          upload and upload.complete("new log")=="226 stored"
          and H.files["launcher_log.txt"]=="new log")
    local _,anywhere=ftp:handle("STOR /.lovegame/data")
    check("STOR reaches arbitrary save paths",
          anywhere and anywhere.complete("x")=="226 stored"
          and H.files[".lovegame/data"]=="x")
    check("traversal and NUL stay rejected",
          ftp:handle("STOR /../launcher/app.lua")=="550 invalid path"
          and ftp:handle("RETR /launcher/app\0.lua")=="550 invalid path")
    local r,plan=ftp:handle("RETR launcher_log.txt")
    check("FTP can retrieve any file",r:find("150") and plan.data=="new log")
    -- DELE anywhere; the harness remove covers it
    H.files["launcher/old_module.lua"]="deprecated"
    check("DELE removes any file",
          ftp:handle("DELE /launcher/old_module.lua"):find("250 deleted",1,true)
          and H.files["launcher/old_module.lua"]==nil)
    check("DELE refuses directories and missing files",
          ftp:handle("DELE /launcher")=="550 not a file"
          and ftp:handle("DELE /launcher/ghost.lua")=="550 not found")
    check("RMD of an absent path is refused",
          ftp:handle("RMD /save")=="550 not found")

    -- ---------------------------------------------------------- mounts
    -- A second backend routed under save/account/<uid>, mirroring the
    -- Switch's save-data taxonomy; the root stays the default backend.
    H.files["uidA:/profile/settings.meta"]="uidA settings"
    H.files["uidA:/profile"]="dir-marker"
    local backend_calls={}
    local uidafs={
        ---@param p string
        ---@return table? info
        getInfo=function(p)
            backend_calls[#backend_calls+1]="getInfo:"..p
            if p=="profile" then return {type="directory",size=0} end
            if p=="profile/settings.meta" then return {type="file",size=13} end
            local v=H.files["uidA:/"..p]
            if v==nil then return nil end
            if type(v)=="table" then return v end
            return {type="file",size=#v}
        end,
        ---@param p string
        ---@return string? data
        read=function(p) return p=="profile/settings.meta" and "uidA settings" or nil end,
        ---@param p string
        ---@param d string
        ---@return boolean success
        write=function(p,d) H.files["uidA:/"..p]=d; return true end,
        ---@param p string
        ---@return boolean success
        remove=function(p) H.files["uidA:/"..p]=nil; return true end,
        ---@param p string
        ---@return boolean success
        createDirectory=function(p) H.files["uidA:/"..p]={type="directory"}; return true end,
        ---@param p string
        ---@return string[] items
        getDirectoryItems=function(p)
            return p=="" and {"profile"} or {"settings.meta"}
        end,
    }
    local mftp=require("launcher.ftp").new(fs,{ip="192.168.131.151",port=5001,
        mounts={{prefix="save/account/0123abcd",fs=uidafs}}})
    check("CWD descends the synthetic mount tree",
          mftp:handle("CWD /save/account/0123abcd")=="250 directory changed"
          and mftp:handle("PWD")=='257 "/save/account/0123abcd"')
    local _,mlist=mftp:handle("LIST /save/account/0123abcd")
    check("mounted LIST routes to the backend",
          mlist.data:find("profile") and mlist.data:find("drwx"))
    local _,mlist2=mftp:handle("LIST /save/account/0123abcd/profile")
    check("mounted subdirectory LIST works",
          mlist2.data:find("settings.meta") and mlist2.data:find("%-rw"))
    local _,mretr=mftp:handle("RETR /save/account/0123abcd/profile/settings.meta")
    check("mounted RETR reads through the backend",mretr.data=="uidA settings")
    local _,mstor=mftp:handle("STOR /save/account/0123abcd/new.txt")
    check("mounted STOR writes through the backend",
          mstor and mstor.complete("hello")=="226 stored"
          and H.files["uidA:/new.txt"]=="hello")
    check("mounted DELE removes through the backend",
          mftp:handle("DELE /save/account/0123abcd/new.txt")
              :find("250 deleted",1,true)
          and H.files["uidA:/new.txt"]==nil)
    -- A grafted mount need not implement everything. The write commands
    -- always answered 502 for a method a backend lacks; retrieval and
    -- storage used to call straight through and raise inside handle.
    local statonly={
        ---@param p string
        ---@return table? info
        getInfo=function(p)
            if p=="" then return {type="directory",size=0} end
            if p=="locked.txt" then return {type="file",size=4} end
            return nil
        end,
        ---@param p string
        ---@return string[]
        getDirectoryItems=function(p) return {"locked.txt"} end,
    }
    local sftp=require("launcher.ftp").new(fs,{ip="192.168.131.151",port=5001,
        mounts={{prefix="save/readonly",fs=statonly}}})
    check("RETR from a mount that cannot read answers 502, not a raise",
          sftp:handle("RETR /save/readonly/locked.txt")=="502 not implemented")
    check("STOR to a mount that cannot write refuses before the transfer",
          sftp:handle("STOR /save/readonly/new.txt")=="502 not implemented")
    check("and a stat-only mount still lists",
          select(2,sftp:handle("LIST /save/readonly")).data:find("locked.txt")~=nil)

    check("mount tree cannot be created over or removed",
          mftp:handle("MKD /save/account")=="550 already exists"
          and mftp:handle("RMD /save/account")==
              "550 the mount tree is not a real directory")
    local _,synthetic=mftp:handle("LIST /save/account")
    check("synthetic account listing shows mounted uids",
          synthetic.data:find("0123abcd"))
    local _,mroot=mftp:handle("LIST /")
    check("root listing is real and includes the mount tree",
          mroot.data:find("launcher") and mroot.data:find("save")
          and mroot.data:find("launcher_log.txt"))
    check("RMD refuses the synthetic mount tree",
          mftp:handle("RMD /save")=="550 the mount tree is not a real directory")
    check("mounted SIZE reports backend metadata",
          mftp:handle("SIZE /save/account/0123abcd/profile/settings.meta")=="213 13")
    check("root paths still reach the default backend",
          mftp:handle("RETR /launcher_log.txt"):find("150",1,true))
    -- ftp_server forwards session mount options to each control session
    do
        local mounted_core
        local fake_core_new
        local okm,mod=pcall(require,"launcher.ftp")
        local saved_new=mod.new
        ---@param fsi table
        ---@param opts table?
        ---@return table session
        mod.new=function(fsi,opts)
            mounted_core={fs=fsi,mounts=opts and opts.mounts}
            return saved_new(fsi,opts)
        end
        local io3={
            ---@return integer fd
            ---@return string peer
            accept=function() return 60,"192.168.131.20:9" end,
            ---@return nil data
            ---@return string reason
            recv=function() return nil,"would_block" end,
            ---@param _ any
            ---@param d string
            ---@return integer bytes
            send=function(_,d) return #d end,
            ---@return nil
            close=function() end,
        }
        local srv3=require("launcher.ftp_server").new(io3,fs,100,101,
            "192.168.131.151",5001,nil,
            ---@return nil
            function()end,
            {mounts={{prefix="save/account/0123abcd",fs=uidafs}}})
        for _=1,4 do srv3:step() end
        mod.new=saved_new
        check("ftp_server threads mounts into session cores",
              mounted_core and mounted_core.mounts
              and mounted_core.mounts[1].prefix=="save/account/0123abcd")
        srv3:close_all("test")
    end

    local ctl="USER nx\r\nPASS secret\r\nPASV\r\nSTOR /launcher/fromftp.lua\r\n"..
              "PASV\r\nRETR /launcher/fromftp.lua\r\nQUIT\r\n"
    local uploaded={"return 7",""}
    local output,data_output,closedfds,events_ftp="","",{},{ }
    local got_ctl,data_clients=false,0
    -- A real client opens its data socket only AFTER it reads the 227
    -- reply, and the listener reports would_block until then. Modelling
    -- that is what makes stale-backlog handling testable at all.
    ---@return boolean available
    local function passive_offers()
        local sent=select(2,output:gsub("227 ",""))
        return sent>data_clients
    end
    local fake={
        ---@param fd integer
        ---@return integer? client
        ---@return string peer_or_reason
        accept=function(fd)
            if fd==100 then
                if got_ctl then return nil,"would_block" end
                got_ctl=true;return 11,"192.168.131.20:12345"
            end
            if not passive_offers() then return nil,"would_block" end
            data_clients=data_clients+1
            return 11+data_clients,"192.168.131.20:12346"
        end,
        ---@param fd integer
        ---@return string? data
        ---@return string? reason
        recv=function(fd)
            if fd==11 then
                if ctl=="" then return nil,"would_block" end
                local bytes=ctl;ctl="";return bytes
            end
            if fd==12 then return table.remove(uploaded,1) or "" end
            return "","eof"
        end,
        ---@param fd integer
        ---@param text string
        ---@return integer bytes
        send=function(fd,text)
            local n=fd==11 and #text or math.min(3,#text)
            if fd==11 then output=output..text:sub(1,n)
            else data_output=data_output..text:sub(1,n) end
            return n
        end,
        ---@param fd integer
        ---@return nil
        close=function(fd)closedfds[#closedfds+1]=fd end,
    }
    local server=require("launcher.ftp_server").new(fake,fs,100,101,
        "192.168.131.151",5001,nil,
        ---@param kind string
        ---@param detail string
        ---@return nil
        function(kind,detail)events_ftp[#events_ftp+1]=kind.." "..detail end)
    for _=1,120 do server:step();if closedfds[#closedfds]==11 then break end end
    check("FTP serves more than one control session",server.max_sessions>=2)
    check("FTP PASV STOR/RETR roundtrip survived partial data sends",
          server.transfers==2 and H.files["launcher/fromftp.lua"]=="return 7"
          and data_output=="return 7" and output:find("226 stored"))
    check("FTP closed both data clients and control",#closedfds==3 and closedfds[3]==11)
    local trace=table.concat(events_ftp,"\n")
    check("FTP logs peers, commands, transfer counts and disconnects",
          trace:find("connect.*192.168.131.20")
          and trace:find("command.*STOR /launcher/fromftp.lua")
          and trace:find("transfer.*STOR.*8B")
          and trace:find("data%-disconnect")
          and trace:find("disconnect.*192.168.131.20"))
    check("FTP PASS input is redacted",trace:find("PASS %[redacted%]")
          and not trace:find("secret",1,true))

    -- Regression: a connection left queued on the shared passive listener by
    -- an abandoned transfer used to be handed to the NEXT transfer, which
    -- reported a successful send into a dead socket while the real client
    -- waited forever. Stale connections must be dropped, and a transfer may
    -- only bind a data connection from its own control address.
    do
        local closed,sent,evts={},{},{}
        local ctl2="USER nx\r\nPASV\r\nRETR /launcher/fromftp.lua\r\n"
        local offered,accepted_ctl=false,false
        local queue={{fd=70,peer="10.0.0.9:5555"},
                     {fd=71,peer="192.168.131.20:6001"}}
        local io2={
            ---@param fd integer
            ---@return integer? client
            ---@return string peer_or_reason
            accept=function(fd)
                if fd==100 then
                    if accepted_ctl then return nil,"would_block" end
                    accepted_ctl=true;return 11,"192.168.131.20:12345"
                end
                if not offered then return nil,"would_block" end
                local nxt=table.remove(queue,1)
                if not nxt then return nil,"would_block" end
                return nxt.fd,nxt.peer
            end,
            ---@param fd integer
            ---@return string? data
            ---@return string? reason
            recv=function(fd)
                if fd==11 then
                    if ctl2=="" then return nil,"would_block" end
                    local b=ctl2;ctl2="";return b
                end
                return nil,"would_block"
            end,
            ---@param fd integer
            ---@param text string
            ---@return integer bytes
            send=function(fd,text)
                sent[fd]=(sent[fd] or "")..text
                if fd==11 and text:find("227 ") then offered=true end
                return #text
            end,
            ---@param fd integer
            ---@return nil
            close=function(fd)closed[#closed+1]=fd end,
        }
        local srv2=require("launcher.ftp_server").new(io2,fs,100,101,
            "192.168.131.151",5001,nil,
            ---@param k string
            ---@param d string
            ---@return nil
            function(k,d)evts[#evts+1]=k.." "..d end)
        for _=1,80 do srv2:step();if (sent[71] or ""):find("return 7") then break end end
        local log2=table.concat(evts,"\n")
        check("stale queued data connection is never written to",sent[70]==nil)
        check("stale queued data connection is reported and closed",
              log2:find("stale queued data connection")~=nil
              and (
              ---@return boolean found
              function() for _,fd in ipairs(closed) do
                     if fd==70 then return true end end return false end)())
        check("transfer binds the data connection from its own address",
              (sent[71] or ""):find("return 7",1,true)~=nil)
    end

    -- A stale FTP control session also consumes one of the four slots.
    -- Even an established data socket must expire if no bytes move.
    do
        local now,closed,accepted=0,{},0
        local io_idle={
            ---@param fd integer
            ---@return integer? client
            ---@return string peer_or_reason
            accept=function(fd)
                if fd==100 and accepted==0 then
                    accepted=1;return 81,"192.168.131.20:4000"
                end
                return nil,"would_block"
            end,
            ---@return nil data
            ---@return string reason
            recv=function()return nil,"would_block" end,
            ---@param _ any
            ---@param data string
            ---@return integer bytes
            send=function(_,data)return #data end,
            ---@param fd integer
            ---@return nil
            close=function(fd)closed[#closed+1]=fd end,
        }
        local server=require("launcher.ftp_server").new(io_idle,fs,100,101,
            "192.168.131.151",5001,
            ---@return number time
            function()return now end)
        server:step();server:step() -- accept and write greeting
        now=89;server:step()
        check("FTP keeps a control session before its idle timeout",
              server:sessions_open()==1)
        now=91;server:step()
        check("FTP expires a stale control session",
              server:sessions_open()==0 and closed[#closed]==81)
    end

    -- A second client must be accepted rather than hang, and the cap must be
    -- enforced with a status instead of a silent queue.
    do
        local sent,closed={},{}
        local next_fd=20
        local io3={
            ---@param fd integer
            ---@return integer? client
            ---@return string peer_or_reason
            accept=function(fd)
                if fd~=100 then return nil,"would_block" end
                next_fd=next_fd+1
                if next_fd>26 then return nil,"would_block" end
                return next_fd,("192.168.131.%d:5000"):format(next_fd)
            end,
            ---@return nil data
            ---@return string reason
            recv=function() return nil,"would_block" end,
            ---@param fd integer
            ---@param text string
            ---@return integer bytes
            send=function(fd,text) sent[fd]=(sent[fd] or "")..text;return #text end,
            ---@param fd integer
            ---@return nil
            close=function(fd) closed[#closed+1]=fd end,
        }
        local srv3=require("launcher.ftp_server").new(io3,fs,100,101,
            "192.168.131.151",5001,nil,
            ---@return nil
            function()end)
        for _=1,60 do srv3:step() end
        check("multiple control sessions are served concurrently",
              srv3:sessions_open()==srv3.max_sessions and srv3.max_sessions>1)
        local refused=false
        for _,text in pairs(sent) do
            if text:find("421 too many connections",1,true) then refused=true end
        end
        check("sessions beyond the cap are refused with a status",refused)
        check("refused sessions are closed, not leaked",#closed>0)
        srv3:close_all("roaming rebind")
        check("roaming rebind closes all FTP control sessions",
              srv3:sessions_open()==0 and #closed>=srv3.max_sessions+1)
    end


    -- --------------------------------------------------------------
    -- JSON-RPC 2.0 server (the only wire mode): the "JSONRPC/1" opener
    -- greets the connection, then 4-byte LE length + one message per frame.
    do
        local json=require("launcher.json")
        local OPENER="JSONRPC/1\n"
        ---@param n integer
        ---@return string bytes
        local function le32(n)
            return string.char(n%256,math.floor(n/256)%256,
                math.floor(n/65536)%256,math.floor(n/16777216)%256)
        end
        ---@param t string
        ---@return integer length
        local function rd32(t)
            local a,b,c,d=t:byte(1,4)
            return a+b*256+c*65536+d*16777216
        end
        ---@param stream string
        ---@return string[] frames
        local function frames_of(stream)
            local out={}
            while #stream>=4 do
                local n=rd32(stream)
                assert(n+4<=#stream,"short reply stream")
                out[#out+1]=stream:sub(5,4+n)
                stream=stream:sub(5+n)
            end
            return out
        end
        ---@param stream string
        ---@return table[] replies
        local function decode_replies(stream)
            local out={}
            for _,f in ipairs(frames_of(stream)) do
                local v,e=json.decode(f)
                assert(v,"bad reply json: "..tostring(e))
                out[#out+1]=v
            end
            return out
        end
        ---@param request table
        ---@return string frame
        local function jrq(request)
            local payload=json.encode(request)
            return OPENER..le32(#payload)..payload
        end

        local feed,sent,idx,accepted_once={},"",0,false
        local jio={
            ---@return integer? fd
            ---@return string peer_or_reason
            accept=function()
                if accepted_once then return nil,"would_block" end
                accepted_once=true;return 7,"192.168.131.20:21000"
            end,
            ---@return string? data
            ---@return string? reason
            recv=function()
                idx=idx+1
                local c=feed[idx]
                return (c==nil) and nil or c,(c==nil) and "would_block" or nil
            end,
            ---@param _ any
            ---@param text string
            ---@return integer bytes
            send=function(_,text) sent=sent..text;return #text end,
            ---@return nil
            close=function() end,
        }
        local srv=require("launcher.rpc").new(jio,99,
            ---@return integer time
            {clock=function() return 0 end,
             ---@return table response
             dispatch={attest=function()
                 return {result={identity="test-attest"}} end}})
        local magic_sent=false
        ---@param requests table[]
        ---@return table[] replies
        local function drive(requests)
            feed={};idx=0;sent=""
            for i,r in ipairs(requests) do feed[i]=jrq(r) end
            if magic_sent then
                -- the persistent connection consumed the opener already
                for i in ipairs(requests) do feed[i]=feed[i]:sub(#OPENER+1) end
            end
            magic_sent=true
            for _=1,80 do
                srv:step()
                if not srv.client then break end
                if #frames_of(sent)>=#requests then break end
            end
            return decode_replies(sent)
        end

        local r=drive({{jsonrpc="2.0",id=1,method="eval",
                        params={chunk="return 41+1"}}})
        check("jsonrpc eval returns the marshalled value",
              #r==1 and r[1].id==1 and r[1].result==42
              and r[1].error==nil)

        r=drive({{jsonrpc="2.0",id=2,method="eval",
                  params={chunk='return {a=1,b="x",c={true,false}}'}}})
        check("jsonrpc eval marshals tables",
              r[1].result.a==1 and r[1].result.b=="x"
              and r[1].result.c[1]==true and r[1].result.c[2]==false)

        r=drive({{jsonrpc="2.0",id=3,method="eval",
                  params={chunk="error('boom')"}}})
        check("jsonrpc runtime error carries code 101 and traceback",
              r[1].id==3 and r[1].error.code==101
              and r[1].error.message:find("boom",1,true)
              and type(r[1].error.data.traceback)=="string")

        r=drive({{jsonrpc="2.0",id=4,method="eval",
                  params={chunk="return (((",}}})
        check("jsonrpc compile error is code 100",
              r[1].error.code==100 and r[1].error.message:find("expected",1,true))

        r=drive({{jsonrpc="2.0",id=5,method="eval",
                  params={chunk="local x=0 while true do x=x+1 end",
                          quota=100000}}})
        check("jsonrpc quota aborts an infinite loop with code 102",
              r[1].error.code==102
              and r[1].error.message:find("quota exceeded",1,true))

        r=drive({{jsonrpc="2.0",id=6,method="no_such_method"}})
        check("jsonrpc unknown method is -32601",
              r[1].id==6 and r[1].error.code==-32601)

        r=drive({{jsonrpc="2.0",id=7,method="eval",params={chunk=42}}})
        check("jsonrpc bad params shape is -32602",
              r[1].error.code==-32602)

        feed={le32(9).."{bad json"}
        idx=0;sent=""
        for _=1,40 do srv:step() if not srv.client then break end end
        r=decode_replies(sent)
        check("jsonrpc parse error is -32700 with null id",
              #r==1 and r[1].error.code==-32700 and r[1].id==json.null)

        -- notifications are executed but never answered
        ---@param request table
        ---@return string frame
        local function bare(request)
            local payload=json.encode(request)
            return le32(#payload)..payload
        end
        feed={bare({jsonrpc="2.0",method="eval",
                   params={chunk="return 1"}}),
              bare({jsonrpc="2.0",id=8,method="eval",
                   params={chunk="return 8"}})}
        idx=0;sent=""
        for _=1,60 do srv:step() if not srv.client then break end end
        r=decode_replies(sent)
        check("jsonrpc notification gets no reply",
              #r==1 and r[1].id==8 and r[1].result==8)

        r=drive({{jsonrpc="2.0",id=10,method="eval",params={chunk="return 10"}},
                 {jsonrpc="2.0",id=11,method="eval",params={chunk="return 11"}}})
        check("jsonrpc pipelined replies are ordered",
              #r==2 and r[1].result==10 and r[2].result==11)

        -- load with reload semantics
        r=drive({{jsonrpc="2.0",id=20,method="load",
                  params={name="test.mod",source="return {v=1}"}},
                 {jsonrpc="2.0",id=21,method="eval",
                  params={chunk="return require('test.mod').v"}},
                 {jsonrpc="2.0",id=22,method="load",
                  params={name="test.mod",source="return {v=2}"}},
                 {jsonrpc="2.0",id=23,method="eval",
                  params={chunk="return require('test.mod').v"}}})
        check("jsonrpc load registers and reloads a module",
              r[1].result.loaded=="test.mod" and r[2].result==1
              and r[4].result==2 and r[1].result.digest==r[3].result.digest
              or (r[1].result.loaded=="test.mod" and r[2].result==1
                  and r[4].result==2))

        -- journal records the requests
        r=drive({{jsonrpc="2.0",id=30,method="journal",params={after_seq=0}}})
        local entries=r[1].result
        check("jsonrpc journal returns prior entries with seq and state",
              #entries>=5 and entries[1].seq==1
              and entries[#entries].method=="journal"
              and entries[#entries].state=="running"
              and entries[2].method=="eval" and entries[2].state=="done")

        -- ping and dispatch extension
        r=drive({{jsonrpc="2.0",id=40,method="ping"},
                 {jsonrpc="2.0",id=41,method="attest"}})
        check("jsonrpc ping reports counters",
              -- ping itself is a handled request, so by the time its reply
              -- is read the counter is at least one. It used to be stuck at
              -- zero because nothing ever incremented it.
              r[1].result.handled>=1 and type(r[1].result.seq)=="number"
              and r[1].result.clients==1)
        check("jsonrpc dispatch extensions work",
              r[2].result.identity=="test-attest")

        -- a connection that does not open with the protocol opener is
        -- answered with one readable line, then closed
        do
            local closed,sentb,accepted={},{},0
            ---@return integer? fd
            ---@return string peer_or_reason
            local bad={accept=function()
                    accepted=accepted+1
                    if accepted>1 then return nil,"would_block" end
                    return 11,"192.168.131.20:23000" end,
                ---@return string data
                ---@return nil reason
                recv=function() return "GET / HTTP/1.1",nil end,
                ---@param _ any
                ---@param text string
                ---@return integer bytes
                send=function(_,text) sentb[#sentb+1]=text;return #text end,
                ---@param fd integer
                ---@return nil
                close=function(fd) closed[#closed+1]=fd end}
            ---@return integer time
            local bsrv=require("launcher.rpc").new(bad,99,{clock=function() return 0 end})
            for _=1,8 do bsrv:step() if not bsrv.client then break end end
            check("non-JSON-RPC connection is answered and closed",
                  #closed==1 and bsrv.client==nil
                  and table.concat(sentb)=="JSONRPC/1 expected\n")
        end

        -- a silent client expires and frees its slot
        do
            local time=0
            local closed2,stalled_accepts=0,0
            ---@return integer? fd
            ---@return string peer_or_reason
            local stalled={accept=function()
                    stalled_accepts=stalled_accepts+1
                    if stalled_accepts>1 then return nil,"would_block" end
                    return 12,"192.168.131.20:23001" end,
                ---@return nil data
                ---@return string reason
                recv=function() return nil,"would_block" end,
                ---@return integer bytes
                send=function() return 1 end,
                ---@param fd integer
                ---@return nil
                close=function(fd) closed2=closed2+1 end}
            local ssrv=require("launcher.rpc").new(stalled,99,
                ---@return number time
                {clock=function() return time end,idle_timeout=5})
            ssrv:step() -- accept
            time=4;ssrv:step()
            check("silent jsonrpc client survives before timeout",
                  ssrv.client~=nil and closed2==0)
            time=6;ssrv:step()
            check("silent jsonrpc client expires after timeout",
                  ssrv.client==nil and closed2==1)
        end

        -- Durable stage records: append-only trail + injected committer
        do
            local log=require("launcher.log")
            -- The state that draws is the one that writes these files.
            log.claim_console()
            H.files["launcher_stage.txt"]=nil
            local committed={}
            check("stage records append and commit",
                  log.stage("probe-begin","x=1")=="probe-begin"
                  and H.files["launcher_stage.txt"]:find("STAGE probe%-begin x=1") ~= nil
                  and #committed==0)
            ---@return boolean success
            log.set_committer(function()
                committed[#committed+1]=true
                return true
            end)
            check("stage calls the injected committer",
                  log.stage("probe-mid")=="probe-mid" and #committed==1)
            ---@return nil success
            ---@return string reason
            log.set_committer(function() return nil,"commit result 0x5" end)
            check("a failed commit is recorded, not fatal",
                  log.stage("probe-end")==nil
                  and H.files["launcher_stage.txt"]:find("STAGE%-COMMIT%-FAILED probe%-end commit result 0x5") ~= nil)
            log.set_committer(nil)
            check("committer can be retired",
                  log.stage("probe-tail")=="probe-tail")
        end

        -- The save_commit mount-table walk on a constructed fake table
        do
            local ffi=require("ffi")
            local save_commit=require("launcher.save_commit")
            local registry=require("launcher.offsets")
            local sdk_off=registry.by_id("balatro-1.0.1o").sdk
            -- Fake SDK region with a mount table at this profile's RVA.
            -- the real RVAs reach ~0xb35870, so the fake image must too
            local base=ffi.new("uint8_t[?]",0xb40000+0x2000)
            local raw=tonumber(ffi.cast("uintptr_t",base))
            local sdk=raw+(0x1000-raw%0x1000)%0x1000
            ---@param a integer
            ---@param v integer
            ---@return nil
            local function u64at(a,v)
                local p=ffi.cast("uint64_t*",ffi.cast("uintptr_t",a))
                p[0]=ffi.cast("uint64_t",v)
            end
            -- construct: head -> node(sd) -> node(save) -> head
            local head=sdk+sdk_off.save_mount_head
            local n1=sdk+0x800 local n2=sdk+0x900
            local acc1,acc2=n1-8,n2-8
            u64at(head+8,n1)
            u64at(n1+8,n2)
            u64at(n2+8,head)
            ffi.copy(ffi.cast("void*",ffi.cast("uintptr_t",acc1+24)),"sd\0",3)
            u64at(acc1+40,sdk+0x700)
            ffi.copy(ffi.cast("void*",ffi.cast("uintptr_t",acc2+24)),"save\0",5)
            u64at(acc2+40,sdk+0x600)
            ---@param a any
            ---@return boolean valid
            local host_ok=function(a)
                return type(a)=="number" and a>0x10000 and a%8==0
            end
            local info={sdk_base=sdk,off=sdk_off}
            local got,why=save_commit.find_save_accessor(ffi,info,host_ok)
            check("mount-table walk finds the save accessor",
                  got==acc2, "why="..tostring(why).." got="..tostring(got))
            -- An omitted profile capability refuses without reading code.
            local dropped=setmetatable({save_commit=false},{__index=sdk_off})
            local got2,why2=save_commit.find_save_accessor(
                ffi,{sdk_base=sdk,off=dropped},host_ok)
            check("a missing commit offset refuses the walk",
                  got2==nil and tostring(why2):find("save_commit offset",1,true))
            -- A fully declared profile can still lack a save mount.
            ffi.copy(ffi.cast("void*",ffi.cast("uintptr_t",acc2+24)),"tmp\0",4)
            local got3,why3=save_commit.find_save_accessor(ffi,info,host_ok)
            check("a table without a save mount refuses",
                  got3==nil and tostring(why3):find("mount in table",1,true) ~= nil,
                  "why3="..tostring(why3))
            -- An image that never declared the offsets must refuse before it
            -- reads anything, rather than borrow another image's RVAs. Every
            -- supported image now declares them, so strip one to make this.
            local bare=setmetatable({save_commit=false},{__index=sdk_off})
            local got4,why4=save_commit.find_save_accessor(
                ffi,{sdk_base=sdk,off=bare},host_ok)
            check("an image without save-commit offsets has no committer",
                  got4==nil and tostring(why4):find("declares no",1,true)~=nil,
                  "why4="..tostring(why4))
        end

        -- rpc on_stage fires for large requests only
        do
            local stages={}
            local feed2,idx2,once2={},0,false
            local jio2={
                ---@return integer? fd
                ---@return string peer_or_reason
                accept=function()
                    if once2 then return nil,"would_block" end
                    once2=true;return 7,"192.168.131.20:25000"
                end,
                ---@return string? data
                ---@return string? reason
                recv=function()
                    idx2=idx2+1
                    local c=feed2[idx2]
                    return (c==nil) and nil or c,(c==nil) and "would_block" or nil
                end,
                ---@param _ any
                ---@param text string
                ---@return integer bytes
                send=function(_,text) return #text end,
                ---@return nil
                close=function() end,
            }
            local srv2=require("launcher.rpc").new(jio2,99,
                ---@return integer time
                {clock=function() return 0 end,
                 ---@param entry table
                 ---@param event string
                 ---@return nil
                 on_stage=function(entry,event)
                     stages[#stages+1]=event..":"..tostring(entry.method)
                 end})
            local json=require("launcher.json")
            ---@param n integer
            ---@return string bytes
            local function le32(n)
                return string.char(n%256,math.floor(n/256)%256,
                    math.floor(n/65536)%256,math.floor(n/16777216)%256)
            end
            ---@param id integer
            ---@param chunk string
            ---@return string frame
            local function req(id,chunk)
                local payload=json.encode({jsonrpc="2.0",id=id,method="eval",
                                           params={chunk=chunk}})
                return "JSONRPC/1\n"..le32(#payload)..payload
            end
            -- one connection: only the FIRST request carries the opener
            feed2={req(1,"return 1"),
                   req(2,"return "..string.rep("A",8192)):sub(11)}
            for _=1,40 do srv2:step() if #stages>=2 then break end end
            -- begin fires before the request is parsed (method "?"),
            -- end after dispatch with the resolved method
            check("on_stage fires only for large requests",
                  #stages==2 and stages[1]:find("begin:?",1,true)
                  and stages[2]:find("end:eval",1,true),
                  table.concat(stages,","))
        end

        -- two clients are served concurrently
        do
            local per_fd={}
            local accepted={}
            local s2={}
            local cio={
                ---@return integer? fd
                ---@return string peer_or_reason
                accept=function()
                    if #accepted<2 then
                        accepted[#accepted+1]=true
                        return 6+#accepted,"192.168.131.20:22"..#accepted
                    end
                    return nil,"would_block"
                end,
                ---@param fd integer
                ---@return string? data
                ---@return string? reason
                recv=function(fd)
                    per_fd[fd]=per_fd[fd] or 0
                    per_fd[fd]=per_fd[fd]+1
                    if per_fd[fd]==1 then
                        return jrq({jsonrpc="2.0",id=fd,method="eval",
                                    params={chunk="return "..fd}})
                    end
                    return nil,"would_block"
                end,
                ---@param fd integer
                ---@param text string
                ---@return integer bytes
                send=function(fd,text) s2[fd]=(s2[fd] or "")..text;return #text end,
                ---@return nil
                close=function() end,
            }
            local csrv=require("launcher.rpc").new(cio,99,
                ---@return integer time
                {clock=function() return 0 end})
            for _=1,30 do csrv:step() end
            local a=decode_replies(s2[7] or "")
            local b=decode_replies(s2[8] or "")
            check("two jsonrpc clients are served concurrently",
                  a[1] and a[1].result==7 and b[1] and b[1].result==8
                  and #csrv.clients==2)
            for _=1,10 do csrv:step() end
            check("persistent jsonrpc clients stay connected",
                  #csrv.clients==2 and csrv.client and csrv.client.fd==7)
        end

        -- ------------------------------------------------ eval targeting
        -- A worker-hosted server runs in its own VM but must still be able
        -- to run chunks in the main thread's state, where the launcher table lives. An
        -- unreachable target is an error: silently running a chunk in the
        -- wrong state would read the wrong globals and answer wrongly.
        do
            ---@param opts table
            ---@return table rig
            local function rig(opts)
                local fed, out, taken = {}, "", 0
                local io2={
                    ---@return integer? fd
                    ---@return string peer_or_reason
                    accept=function()
                        if taken>0 then return nil,"would_block" end
                        taken=1;return 5,"10.0.0.9:1"
                    end,
                    ---@return string? data
                    ---@return string? reason
                    recv=function()
                        local c=table.remove(fed,1)
                        return c or nil, c and nil or "would_block"
                    end,
                    ---@param _ any
                    ---@param t string
                    ---@return integer bytes
                    send=function(_,t) out=out..t;return #t end,
                    ---@return nil
                    close=function() end}
                ---@return integer time
                opts.clock=opts.clock or function() return 0 end
                local srv2=require("launcher.rpc").new(io2,99,opts)
                return {srv=srv2,
                        ---@param req table
                        ---@param steps integer?
                        ---@return table[] replies
                        ask=function(req,steps)
                            local text=jrq(req)
                            if taken>0 then text=text:sub(#OPENER+1) end
                            fed[#fed+1]=text
                            for _=1,(steps or 60) do srv2:step() end
                            return decode_replies(out)
                        end,
                        ---@param n integer?
                        ---@return table[] replies
                        pump=function(n)
                            for _=1,(n or 1) do srv2:step() end
                            return decode_replies(out)
                        end}
            end

            -- Main-hosted server (the in-process fallback).
            local m=rig({})
            local r1=m.ask({jsonrpc="2.0",id=1,method="eval",
                            params={chunk="return 1",target="main"}})
            check("a main-hosted server runs main-target evals locally",
                  r1[1] and r1[1].result==1)
            local r2=m.ask({jsonrpc="2.0",id=2,method="eval",
                            params={chunk="return 1",target="worker"}})
            check("a main-hosted server refuses worker-target evals",
                  r2[2] and r2[2].error and r2[2].error.code==105)
            local r3=m.ask({jsonrpc="2.0",id=3,method="eval",
                            params={chunk="return 1",target="elsewhere"}})
            check("an unknown eval target is rejected as a bad param",
                  r3[3] and r3[3].error and r3[3].error.code==-32602)
            local r4=m.ask({jsonrpc="2.0",id=4,method="ping"})
            check("ping reports where the server runs",
                  r4[4].result.host=="main" and r4[4].result.forwards==false)

            -- Worker-hosted server with a forwarder to main.
            local release
            local w=rig({eval_target="worker",
                ---@param params table
                ---@return fun(): table? poll
                eval_forward=function(params)
                    local answered=false
                    ---@param v any
                    ---@return nil
                    release=function(v) answered=v end
                    ---@return table? response
                    return function()
                        if answered then return {result=answered} end
                        return nil
                    end
                end})
            local w1=w.ask({jsonrpc="2.0",id=1,method="eval",
                            params={chunk="return 1",target="worker"}})
            check("a worker-hosted server runs worker-target evals locally",
                  w1[1] and w1[1].result==1)
            check("ping reports a forwarding worker host",
                  w.ask({jsonrpc="2.0",id=2,method="ping"})[2]
                      .result.host=="worker")

            -- The deferred path: no reply until the forwarder settles,
            -- and the server keeps stepping in the meantime.
            local before=w.ask({jsonrpc="2.0",id=3,method="eval",
                                params={chunk="return __LAUNCHER.state",target="main"}},20)
            check("a forwarded eval does not reply while main is working",
                  #before==2)
            check("the client stays connected while its reply is parked",
                  w.srv.client~=nil)
            release("serving")
            local after=w.pump(5)
            check("the forwarded result is delivered when main answers",
                  #after==3 and after[3].id==3 and after[3].result=="serving")

            -- A forwarder that cannot reach main at all fails immediately
            -- rather than parking forever.
            local dead=rig({eval_target="worker",
                ---@return nil callback
                ---@return string reason
                eval_forward=function() return nil,"channel gone" end})
            local d=dead.ask({jsonrpc="2.0",id=1,method="eval",
                              params={chunk="return 1",target="main"}})
            check("an unreachable main thread fails the eval at once",
                  d[1] and d[1].error and d[1].error.code==105
                  and tostring(d[1].error.message):find("channel gone",1,true))

            -- The default target is the SERVING state, not main. Work
            -- belongs where it runs: the race tooling lives in workers and
            -- must never reach across a thread boundary by accident.
            local forwarded=false
            local dflt=rig({eval_target="worker",
                ---@return fun(): table callback
                eval_forward=function()
                    forwarded=true
                    ---@return table response
                    return function() return {result="from-main"} end
                end})
            local dr=dflt.ask({jsonrpc="2.0",id=1,method="eval",
                               params={chunk="return 7*6"}})
            check("eval defaults to the serving state, not main",
                  not forwarded and dr[1] and dr[1].result==42)
            local ex=dflt.ask({jsonrpc="2.0",id=2,method="eval",
                               params={chunk="return 1",target="host"}})
            check('an explicit "host" target also stays local',
                  not forwarded and ex[2] and ex[2].result==1)
        end
    end
end
