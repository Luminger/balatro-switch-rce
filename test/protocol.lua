return function(T,H)
    local check=T.check

    H.files["bl/app.lua"]="old"
    H.files["main.lua"]="return 1"
    H.files["bl_log.txt"]="log evidence"
    local fs=love.filesystem
    local getInfo=fs.getInfo
    fs.getInfo=function(p)
        if p=="bl" or p=="workers" or p=="bl/assets" or p=="payload" then
            return {type="directory",size=0} end
        return getInfo(p)
    end
    local ftp=require("bl.ftp").new(fs,{ip="192.168.131.151",port=5001})
    check("FTP advertises PASV",ftp:handle("PASV"):find("192,168,131,151,19,137")~=nil)
    check("FTP blocks traversal and log overwrite",ftp:handle("STOR /../main.lua")=="550 invalid path"
          and ftp:handle("STOR /bl_log.txt")=="550 invalid path")
    local r,plan=ftp:handle("RETR bl_log.txt")
    check("FTP can retrieve persistent log",r:find("150") and plan.data=="log evidence")
    local _,upload=ftp:handle("STOR /bl/updated.lua")
    check("FTP can write launcher module",upload.complete("return 42")=="226 stored"
          and H.files["bl/updated.lua"]=="return 42")
    -- The console font ships in savedata and must be self-updatable exactly
    -- like code, without widening the allowlist to arbitrary savedata.
    local _,fontput=ftp:handle("STOR /bl/assets/mono.ttf")
    check("FTP can replace the bundled console font",
          fontput and fontput.complete("\0\1fontbytes")=="226 stored"
          and H.files["bl/assets/mono.ttf"]=="\0\1fontbytes")
    check("FTP still refuses non-asset binaries and game saves",
          ftp:handle("STOR /bl/assets/payload.so")=="550 invalid path"
          and ftp:handle("STOR /save.jkr")=="550 invalid path")
    -- payload/<pkg>/ carries experiment modules in their own require()
    -- namespace. It must be writable, must require the package level (so
    -- payload/ cannot become a second flat module directory), and must not
    -- open any path outside itself.
    local _,payloadput=ftp:handle("STOR /payload/ssl/init.lua")
    check("FTP can write an experiment package module",
          payloadput and payloadput.complete("return {}")=="226 stored"
          and H.files["payload/ssl/init.lua"]=="return {}")
    check("FTP refuses payload paths without a package directory",
          ftp:handle("STOR /payload/loose.lua")=="550 invalid path"
          and ftp:handle("STOR /payload/ssl/sub/deep.lua")=="550 invalid path"
          and ftp:handle("STOR /payload/ssl/blob.bin")=="550 invalid path")
    check("FTP MKD only creates allowlisted directories",
          ftp:handle("MKD /payload/ssl"):find('257 "/payload/ssl"',1,true)
          and ftp:handle("MKD /payload/ssl/nested")=="550 invalid directory"
          and ftp:handle("MKD /saves")=="550 invalid directory")
    local _,rootlist=ftp:handle("LIST /")
    check("FTP root listing advertises payload",rootlist.data:find("payload",1,true)~=nil)
    local _,assetlist=ftp:handle("LIST /bl/assets")
    check("FTP lists the asset directory",assetlist and assetlist.data~=nil)
    local _,list=ftp:handle("LIST /bl")
    check("FTP LIST has Unix-style rows",list.data:find("%-rw%-r%-%-r%-%-")
          and list.data:find("updated.lua"))

    local ctl="USER nx\r\nPASS secret\r\nPASV\r\nSTOR /bl/fromftp.lua\r\n"..
              "PASV\r\nRETR /bl/fromftp.lua\r\nQUIT\r\n"
    local uploaded={"return 7",""}
    local output,data_output,closedfds,events_ftp="","",{},{ }
    local got_ctl,data_clients=false,0
    -- A real client opens its data socket only AFTER it reads the 227
    -- reply, and the listener reports would_block until then. Modelling
    -- that is what makes stale-backlog handling testable at all.
    local function passive_offers()
        local sent=select(2,output:gsub("227 ",""))
        return sent>data_clients
    end
    local fake={
        accept=function(fd)
            if fd==100 then
                if got_ctl then return nil,"would_block" end
                got_ctl=true;return 11,"192.168.131.20:12345"
            end
            if not passive_offers() then return nil,"would_block" end
            data_clients=data_clients+1
            return 11+data_clients,"192.168.131.20:12346"
        end,
        recv=function(fd)
            if fd==11 then
                if ctl=="" then return nil,"would_block" end
                local bytes=ctl;ctl="";return bytes
            end
            if fd==12 then return table.remove(uploaded,1) or "" end
            return "","eof"
        end,
        send=function(fd,text)
            local n=fd==11 and #text or math.min(3,#text)
            if fd==11 then output=output..text:sub(1,n)
            else data_output=data_output..text:sub(1,n) end
            return n
        end,
        close=function(fd)closedfds[#closedfds+1]=fd end,
    }
    local server=require("bl.ftp_server").new(fake,fs,100,101,
        "192.168.131.151",5001,nil,
        function(kind,detail)events_ftp[#events_ftp+1]=kind.." "..detail end)
    for _=1,120 do server:step();if closedfds[#closedfds]==11 then break end end
    check("FTP serves more than one control session",server.max_sessions>=2)
    check("FTP PASV STOR/RETR roundtrip survived partial data sends",
          server.transfers==2 and H.files["bl/fromftp.lua"]=="return 7"
          and data_output=="return 7" and output:find("226 stored"))
    check("FTP closed both data clients and control",#closedfds==3 and closedfds[3]==11)
    local trace=table.concat(events_ftp,"\n")
    check("FTP logs peers, commands, transfer counts and disconnects",
          trace:find("connect.*192.168.131.20")
          and trace:find("command.*STOR /bl/fromftp.lua")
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
        local ctl2="USER nx\r\nPASV\r\nRETR /bl/fromftp.lua\r\n"
        local offered,accepted_ctl=false,false
        local queue={{fd=70,peer="10.0.0.9:5555"},
                     {fd=71,peer="192.168.131.20:6001"}}
        local io2={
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
            recv=function(fd)
                if fd==11 then
                    if ctl2=="" then return nil,"would_block" end
                    local b=ctl2;ctl2="";return b
                end
                return nil,"would_block"
            end,
            send=function(fd,text)
                sent[fd]=(sent[fd] or "")..text
                if fd==11 and text:find("227 ") then offered=true end
                return #text
            end,
            close=function(fd)closed[#closed+1]=fd end,
        }
        local srv2=require("bl.ftp_server").new(io2,fs,100,101,
            "192.168.131.151",5001,nil,
            function(k,d)evts[#evts+1]=k.." "..d end)
        for _=1,80 do srv2:step();if (sent[71] or ""):find("return 7") then break end end
        local log2=table.concat(evts,"\n")
        check("stale queued data connection is never written to",sent[70]==nil)
        check("stale queued data connection is reported and closed",
              log2:find("stale queued data connection")~=nil
              and (function() for _,fd in ipairs(closed) do
                     if fd==70 then return true end end return false end)())
        check("transfer binds the data connection from its own address",
              (sent[71] or ""):find("return 7",1,true)~=nil)
    end

    -- A stale FTP control session also consumes one of the four slots.
    -- Even an established data socket must expire if no bytes move.
    do
        local now,closed,accepted=0,{},0
        local io_idle={
            accept=function(fd)
                if fd==100 and accepted==0 then
                    accepted=1;return 81,"192.168.131.20:4000"
                end
                return nil,"would_block"
            end,
            recv=function()return nil,"would_block" end,
            send=function(_,data)return #data end,
            close=function(fd)closed[#closed+1]=fd end,
        }
        local server=require("bl.ftp_server").new(io_idle,fs,100,101,
            "192.168.131.151",5001,function()return now end)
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
            accept=function(fd)
                if fd~=100 then return nil,"would_block" end
                next_fd=next_fd+1
                if next_fd>26 then return nil,"would_block" end
                return next_fd,("192.168.131.%d:5000"):format(next_fd)
            end,
            recv=function() return nil,"would_block" end,
            send=function(fd,text) sent[fd]=(sent[fd] or "")..text;return #text end,
            close=function(fd) closed[#closed+1]=fd end,
        }
        local srv3=require("bl.ftp_server").new(io3,fs,100,101,
            "192.168.131.151",5001,nil,function()end)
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
        local json=require("bl.json")
        local OPENER="JSONRPC/1\n"
        local function le32(n)
            return string.char(n%256,math.floor(n/256)%256,
                math.floor(n/65536)%256,math.floor(n/16777216)%256)
        end
        local function rd32(t)
            local a,b,c,d=t:byte(1,4)
            return a+b*256+c*65536+d*16777216
        end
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
        local function decode_replies(stream)
            local out={}
            for _,f in ipairs(frames_of(stream)) do
                local v,e=json.decode(f)
                assert(v,"bad reply json: "..tostring(e))
                out[#out+1]=v
            end
            return out
        end
        local function jrq(request)
            local payload=json.encode(request)
            return OPENER..le32(#payload)..payload
        end

        local feed,sent,idx,accepted_once={},"",0,false
        local jio={
            accept=function()
                if accepted_once then return nil,"would_block" end
                accepted_once=true;return 7,"192.168.131.20:21000"
            end,
            recv=function()
                idx=idx+1
                local c=feed[idx]
                return (c==nil) and nil or c,(c==nil) and "would_block" or nil
            end,
            send=function(_,text) sent=sent..text;return #text end,
            close=function() end,
        }
        local srv=require("bl.rpc").new(jio,99,
            {clock=function() return 0 end,
             dispatch={attest=function()
                 return {result={identity="test-attest"}} end}})
        local magic_sent=false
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
              r[1].result.handled==0 and type(r[1].result.seq)=="number"
              and r[1].result.clients==1)
        check("jsonrpc dispatch extensions work",
              r[2].result.identity=="test-attest")

        -- a connection that does not open with the protocol opener is
        -- answered with one readable line, then closed
        do
            local closed,sentb,accepted={},{},0
            local bad={accept=function()
                    accepted=accepted+1
                    if accepted>1 then return nil,"would_block" end
                    return 11,"192.168.131.20:23000" end,
                recv=function() return "GET / HTTP/1.1",nil end,
                send=function(_,text) sentb[#sentb+1]=text;return #text end,
                close=function(fd) closed[#closed+1]=fd end}
            local bsrv=require("bl.rpc").new(bad,99,{clock=function() return 0 end})
            for _=1,8 do bsrv:step() if not bsrv.client then break end end
            check("non-JSON-RPC connection is answered and closed",
                  #closed==1 and bsrv.client==nil
                  and table.concat(sentb)=="JSONRPC/1 expected\n")
        end

        -- a silent client expires and frees its slot
        do
            local time=0
            local closed2,stalled_accepts=0,0
            local stalled={accept=function()
                    stalled_accepts=stalled_accepts+1
                    if stalled_accepts>1 then return nil,"would_block" end
                    return 12,"192.168.131.20:23001" end,
                recv=function() return nil,"would_block" end,
                send=function() return 1 end,
                close=function(fd) closed2=closed2+1 end}
            local ssrv=require("bl.rpc").new(stalled,99,
                {clock=function() return time end,idle_timeout=5})
            ssrv:step() -- accept
            time=4;ssrv:step()
            check("silent jsonrpc client survives before timeout",
                  ssrv.client~=nil and closed2==0)
            time=6;ssrv:step()
            check("silent jsonrpc client expires after timeout",
                  ssrv.client==nil and closed2==1)
        end

        -- two clients are served concurrently
        do
            local per_fd={}
            local accepted={}
            local s2={}
            local cio={
                accept=function()
                    if #accepted<2 then
                        accepted[#accepted+1]=true
                        return 6+#accepted,"192.168.131.20:22"..#accepted
                    end
                    return nil,"would_block"
                end,
                recv=function(fd)
                    per_fd[fd]=per_fd[fd] or 0
                    per_fd[fd]=per_fd[fd]+1
                    if per_fd[fd]==1 then
                        return jrq({jsonrpc="2.0",id=fd,method="eval",
                                    params={chunk="return "..fd}})
                    end
                    return nil,"would_block"
                end,
                send=function(fd,text) s2[fd]=(s2[fd] or "")..text;return #text end,
                close=function() end,
            }
            local csrv=require("bl.rpc").new(cio,99,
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
    end
end
