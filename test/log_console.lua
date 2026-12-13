---@param T table|{check: fun(string, any, any?): nil}
---@param H table
---@return nil
return function(T,H)
    local check=T.check
    H.files["conf.lua"]="return 1"
    H.files["main.lua"]="return 2"
    H.files["launcher/a.lua"]="return 3"
    local log=require("launcher.log")
    check("logging API requires explicit severity and has no log method",
          log.log==nil and type(log.info)=="function" and
          type(log.warn)=="function" and type(log.error)=="function" and
          type(log.success)=="function")
    check("severity cannot masquerade as a facility or worker suffix",
          not pcall(log.error,"ERROR","not a facility") and
          not pcall(log.info,"RPCW","not a facility") and
          not pcall(log.info,"FTPW","not a facility"))
    -- This stands in for main, which claims the console at boot: a state that
    -- draws keeps its lines and writes them to the log file.
    log.claim_console()
    log.identify_build()
    check("build identification records credit without a duplicate boot line",
          H.log():find("github.com/luminger",1,true)
          and not H.log():find("%[BOOT%]"))
    log.success("GAME", "Balatro 1.0.1f-FULL / launcher " .. log.build_id)
    check("every log line carries a timestamp",
        ---@return boolean
        (function()
        local n=0
        for line in H.log():gmatch("[^\n]+") do
            n=n+1
            if not line:match("^%d%d:%d%d:%d%d%.%d%d%d  ") then return false end
        end
        return n>0
    end)())
    check("screen log is stamped identically to the file",
          log.lines[1]:match("^%d%d:%d%d:%d%d%.%d%d%d  S %[GAME%]")~=nil)
    check("timestamps carry milliseconds, not an elapsed-seconds column",
          log.timestamp():match("^%d%d:%d%d:%d%d%.%d%d%d$")~=nil
          and not H.log():find("%d%.%ds  "))
    -- Stamps must never run backwards: the sub-second part is anchored to
    -- the monotonic timer rather than sampled from a second clock.
    check("timestamps are monotonic",
        ---@return boolean
        (function()
        local prev=nil
        for i=1,8 do
            local now=log.timestamp()
            if prev and now<prev then return false end
            prev=now
        end
        return true
    end)())
    -- A worker has no love.timer, and os.clock is fixed on the target.
    -- Its verified native timer is injected without changing main's clock.
    local synthetic = 10
    ---@return number
    local function worker_clock() return synthetic end
    log.set_clock(worker_clock)
    local first = log.timestamp()
    synthetic = synthetic + 0.625
    local second = log.timestamp()
    synthetic = synthetic + 0.625
    local third = log.timestamp()
    check("injected worker clock advances seconds and milliseconds",
          first ~= second and second ~= third and
          second:sub(-4) == ".625" and third:sub(-4) == ".250")
    log.set_clock(nil)
    check("no boot count or uptime",not H.files["launcher_boots.txt"]
          and not H.log():find("uptime") and not H.log():find("boot #"))
    check("manifest identifies installed Lua",#log.manifest==3 and log.build_id:match("^%x%x%x%x%x%x%x%x$"))
    -- The per-file hashes are NOT logged at boot: they went in front of
    -- every operator and into the save's log file on every launch, for a
    -- fact that is wanted rarely. payloads/manifest.lua reports them on
    -- demand; log.manifest above stays in memory for the paths that have
    -- no RPC to push a payload over.
    check("boot does not dump per-file hashes",H.log():find("%[HASH%]")==nil)

    -- Save logging is a switch, default on. Off, lines still reach the
    -- screen and the console channel but nothing touches the save - a run
    -- doing heap-sensitive work can silence every fsp-srv write.
    do
        check("save logging is on by default", log.file_logging()==true)
        local before=H.log()
        check("turning it off reports the new state", log.set_file_logging(false)==false)
        log.info("SYS","this line is not written to the save")
        log.phase("net:dark")
        check("a line logged with save logging off never reaches the file",
              H.log()==before and log.lines[#log.lines]:find("not written to the save",1,true))
        check("the phase breadcrumb is not written either",
              (H.files["launcher_phase.txt"] or "")~="net:dark")
        check("turning it back on resumes writing", log.set_file_logging(true)==true)
        log.info("SYS","this line is written again")
        check("a line logged with it back on reaches the file",
              H.log():find("this line is written again",1,true)~=nil)
    end

    -- The console display filter narrows what is DRAWN by level and
    -- facility; the record (ring and save) is untouched. Default: all shown.
    do
        check("everything is displayed by default",
              log.displayed("12:00:00.000  I [RPC] hi")==true
              and log.displayed("12:00:00.000  E [FS] boom")==true)
        log.set_display({facilities={"FS","OPERATOR"}})
        check("a facility filter draws only the named facilities",
              log.displayed("12:00:00.000  I [FS] kept")==true
              and log.displayed("12:00:00.000  I [RPC] hidden")==false)
        log.set_display({levels={"E","W"}})
        check("a level filter draws only the named levels",
              log.displayed("12:00:00.000  E [RPC] kept")==true
              and log.displayed("12:00:00.000  I [RPC] hidden")==false)
        log.set_display({levels={"E"}, facilities={"FS"}})
        check("both axes must pass",
              log.displayed("12:00:00.000  E [FS] kept")==true
              and log.displayed("12:00:00.000  E [RPC] hidden")==false
              and log.displayed("12:00:00.000  I [FS] hidden")==false)
        check("a line without the stamped shape is never hidden",
              log.displayed("a bare line")==true)
        check("an unknown display level or facility is refused",
              not pcall(log.set_display,{levels={"X"}})
              and not pcall(log.set_display,{facilities={"NOPE"}}))
        log.set_display()
        check("clearing the filter shows everything again",
              log.displayed("12:00:00.000  I [RPC] hi")==true)
    end
    check("game and build appear in one detection line",
          H.log():find("S %[GAME%] Balatro 1%.0%.1f%-FULL / launcher %x%x%x%x%x%x%x%x")~=nil
          and not H.log():find("%[BOOT%]"))
    local app_source=assert(io.open("src/launcher/app.lua")):read("*a")
    check("an early unavailable save mount is deferred for retry",
          not app_source:find("durable stage committer armed",1,true)
          and app_source:find("Crash breadcrumb commit deferred:",1,true)
          and app_source:find("state ~= \"armed\"",1,true))
    local getDirectoryItems=love.filesystem.getDirectoryItems
    ---@param dir string
    ---@return string[]
    love.filesystem.getDirectoryItems=function(dir)
        if dir=="workers" then error("directory does not exist") end
        return getDirectoryItems(dir)
    end
    local id,n=require("launcher.fingerprint").compute()
    check("missing old worker directory does not break fingerprint",id==log.build_id and n==3)
    love.filesystem.getDirectoryItems=getDirectoryItems
    log.phase("network:socket")
    check("phase breadcrumb persists",H.files["launcher_phase.txt"]=="network:socket")
    check("contained Lua errors are logged",log.try("synthetic",
          ---@return nil
          function()error("boom")end)==nil
          and H.log():find("E %[APP%] synthetic")~=nil)

    -- When the image is unknown there is no RPC to push a payload over, so
    -- that one path still puts the manifest on screen - as ordinary log
    -- content, with no widget between the status bar and the first event.
    check("the manifest can still be dumped on demand",log.dump_manifest()
          and
          ---@return boolean
          (function()
        for _,line in ipairs(log.lines) do
            if line:find("[HASH]",1,true) then return true end
        end
        return false
    end)())
    log.lines={}
    for i=1,180 do log.lines[i]=("event %03d"):format(i) end
    local console=require("launcher.console")
    ---@return string
    console.clock=function() return "2026-11-08 12:34:56 UTC" end
    console.draw("RPC 192.168.131.151:9026    FTP 192.168.131.151:5000")
    local brand,credit,recent,evicted=false,false,false,true
    local bar_y=H.printed[1].y
    local clock_item,brand_item,state_item=nil,nil,nil
    for _,item in ipairs(H.printed) do
        if item.y~=bar_y then break end
        if item.text:find("LÖVE 2D // SWITCH RCE",1,true) then brand=true;brand_item=item end

        if item.text:find("12:34:56",1,true) then clock_item=item end
        if item.text:find("RPC ",1,true) then state_item=item end
    end
    for _,item in ipairs(H.printed) do
        if item.text=="event 180" then recent=true end
        if item.text=="event 001" then evicted=false end
    end
    check("brand and endpoints share the status bar",brand and state_item~=nil)

    -- The grid is one cell per CHARACTER. The brand carries the only
    -- multibyte text the console draws, and a byte-per-cell pipeline would
    -- both mis-measure it and hand LOVE half of a sequence.
    do
        check("a multibyte string measures in characters, not bytes",
              console.display_len("LÖVE")==4 and #"LÖVE"==5
              and console.display_len("ascii")==5)
        -- Undrawable bytes still occupy their cell, so columns stay aligned.
        check("a stray continuation byte counts as one cell",
              console.display_len("a\xa0b")==3)
        -- A fold must never cut inside a sequence: every row has to be
        -- decodable on its own.
        local rows=console.fold(("LÖVE "):rep(40),20,0)
        local clean=true
        for _,row in ipairs(rows or {}) do
            local i=1
            while i<=#row do
                local b=row:byte(i)
                if b>=0xc0 then
                    -- a lead byte must be followed by its continuations
                    local n=(b>=0xf0 and 4) or (b>=0xe0 and 3) or 2
                    if i+n-1>#row then clean=false end
                    i=i+n
                elseif b>=0x80 then clean=false; i=i+1
                else i=i+1 end
            end
            if console.display_len(row)>20 then clean=false end
        end
        check("folded rows never split a multibyte sequence",rows~=nil and clean)
    end
    -- Credits are a pinned bottom-right footer, never a log event.
    local bottom_y,footer_item=0,nil
    for _,item in ipairs(H.printed) do
        if item.y>bottom_y then bottom_y=item.y end
    end
    for _,item in ipairs(H.printed) do
        if item.text:find("github.com/luminger",1,true) then footer_item=item end
    end
    check("credits are a footer at the bottom",footer_item
          and footer_item.y==bottom_y and footer_item.y>bar_y)
    -- The footer needs its own band and hairline, like the bar, or the text
    -- floats on the background. Both are full-width fills at the bottom.
    local band,rule=false,false
    for _,r in ipairs(H.rects or {}) do
        if r.x==0 and r.w==1280 and r.y<footer_item.y and r.y>bar_y then
            if r.h==1 then rule=true elseif r.h>=footer_item.y-r.y then band=true end
        end
    end
    check("footer has a background band",band)
    check("footer has a separator hairline",rule)
    -- The log must run up to the footer: a reserved bottom margin on top of
    -- the band wasted a whole row and left a visible dead strip.
    local L=console.layout
    check("footer sits flush with the bottom edge",
          L.footer>0 and L.floor+L.footer==love.graphics.getHeight())
    check("no wasted row between the log and the footer",
          L.floor-L.last_bottom<L.step,
          ("floor %d last %d step %d"):format(L.floor,L.last_bottom,L.step))
    check("log fills the viewport",L.rows==L.capacity and L.capacity>10)
    check("log viewport stops above the footer",
        ---@return boolean
        (function()
        for _,item in ipairs(H.printed) do
            if item.text:find("^event ") and item.y>=footer_item.y then return false end
        end
        return true
    end)())
    check("credits footer is right-aligned",footer_item
          and footer_item.x+#footer_item.text*console.metrics().cell
              <=1280-math.floor(1280*0.012)+1
          and footer_item.x>1280*0.3)
    check("footer offers the project, spelled correctly, with no byline",
          footer_item
          and footer_item.text=="Free and open source, download at: "..
              "https://github.com/luminger/love2d-switch-rce"
          and not footer_item.text:lower():find("brakhane",1,true))
    check("credits are not a log event",
        ---@return boolean
        (function()
        for _,line in ipairs(log.lines) do
            if line:find("CREDIT",1,true) then return false end
        end
        return true
    end)())
    credit=footer_item~=nil
    -- The clock belongs at the right edge, after everything else.
    local cellw=console.metrics().cell
    check("clock is right-aligned on the status bar",clock_item
          and clock_item.y==bar_y
          and clock_item.x>1280*0.75
          and clock_item.x+#clock_item.text*cellw<=1280-math.floor(1280*0.012)+1)
    check("brand sits left of the clock",brand_item and brand_item.x<clock_item.x)
    check("no LIVE label is rendered",
        ---@return boolean
        (function()
        for _,item in ipairs(H.printed) do
            if item.text:find("LIVE",1,true) then return false end
        end
        return true
    end)())
    check("each service shows its own address and port",
          state_item.text:find("RPC 192.168.131.151:9026",1,true)
          and state_item.text:find("FTP 192.168.131.151:5000",1,true))
    check("old events evicted, latest event visible",evicted and recent)
    local first_event_y=nil
    for _,item in ipairs(H.printed) do
        if item.text:find("^event ") and (not first_event_y or item.y<first_event_y) then
            first_event_y=item.y
        end
    end
    local step=love.graphics.newFont(15):getHeight()+4
    check("log starts immediately below the bar",first_event_y
          and first_event_y-bar_y<=step*2+16,first_event_y)
    check("no pinned widget survives between bar and log",
          console.grid==nil)
    H.printed={}
    log.lines[181]="event 181"
    console.invalidate() -- direct line mutation bypasses the generation
    console.draw("RPC 192.168.131.151:9026    FTP 192.168.131.151:5000")
    check("status bar stays pinned when events advance",H.printed[1].y==bar_y)
    H.printed={}
    ---@return number
    love.graphics.getWidth=function()return 1920 end
    ---@return number
    love.graphics.getHeight=function()return 1080 end
    console.draw("RPC 192.168.131.151:9026    FTP 192.168.131.151:5000")

    -- Long RPC/FTP events must FOLD inside the viewport. Nothing may be
    -- drawn past the right margin, and the newest event must stay visible.
    local margin=math.max(12,math.floor(1920*0.012))
    local long="I [RPC] call #7 192.168.128.6:52464 207B local l=require(\"launcher.log\");"..
               "local out={};for i=math.max(1,#l.lines-14),#l.lines do out[#out+1]=l.lines[i] end"
    log.lines={}
    for i=1,6 do log.lines[i]=("event %03d"):format(i) end
    log.lines[7]=long
    H.printed={}
    console.invalidate()
    console.draw("RPC 192.168.131.151:9026    FTP 192.168.131.151:5000")
    local cell=console.metrics().cell
    check("console renders with a monospace cell",console.metrics().mono and cell>0)
    local widest,folded_rows,tail_seen=0,0,false
    for _,item in ipairs(H.printed) do
        local right_edge=item.x+#item.text*cell
        widest=math.max(widest,right_edge)
        if item.text:find("%[RPC%] call #7") then folded_rows=folded_rows+1 end
        if item.text:find("l.lines[i] end",1,true) then tail_seen=true end
    end
    check("no drawn row overflows the window",widest<=1920-margin+1,widest)
    check("long RPC event is wrapped, not clipped",folded_rows==1 and tail_seen)
    -- Wrapping must break AFTER the tag, never inside the timestamp/tag
    -- prefix, so continuation rows start under the message text.
    local stamped="21:48:07.312  I [RPC] call #7 192.168.128.6:52464 207B "..
                  "local l=require(\"launcher.log\");local out={};return out"
    local tag_indent=console.indent_for(stamped,80)
    check("indent clears the timestamp and the tag",
          tag_indent==#"21:48:07.312  I [RPC] "
          and stamped:sub(1,tag_indent):find("%[RPC%] $")~=nil
          and stamped:sub(tag_indent+1,tag_indent+4)=="call")
    local rows=console.fold(stamped,80,tag_indent)
    check("fold respects the column limit",rows and #rows>=2)
    local over=false
    for _,row in ipairs(rows or {}) do if #row>80 then over=true end end
    check("no folded row exceeds the limit",not over)
    check("continuation rows start under the message, past the tag",
          rows[2]:sub(1,tag_indent)==(" "):rep(tag_indent)
          and rows[2]:sub(tag_indent+1,tag_indent+1)~=" ")
    check("no continuation row repeats or splits the tag",
          not rows[2]:find("%[RPC%]") and not rows[2]:find("^%s*RPC%]"))
    check("untagged lines fall back to the stamp width",
          console.indent_for("21:48:07.312  plain text here",80)
              ==#"21:48:07.312  ")
    check("short lines are not folded",console.fold("event 001",80,14)==nil)
    local same=console.fold(stamped,80,tag_indent)
    check("folding is cached per width",same==rows)

    -- The status clock is an uptime counter, not a wall time: nobody needs
    -- the civil date on the console, and per-line log stamps keep their own
    -- HH:MM:SS.mmm time regardless.
    check("app status clock is an uptime counter",
          ---@return boolean
          (function()
              local app=require("launcher.app")
              local c=app.clock()
              return c:match("^UPTIME %d%d:%d%d:%d%d$")~=nil
          end)())
    check("log lines still carry a wall HH:MM:SS.mmm stamp",
          log.timestamp():match("^%d%d:%d%d:%d%d%.%d%d%d$")~=nil)

    -- Frame gating: an unchanged frame neither draws nor presents (the
    -- custom love.run skips present for gated frames); a change draws
    do
        local status="RPC 192.168.131.151:9026    FTP 192.168.131.151:5000"
        console.invalidate()
        check("a changed frame is needed",
              console.needs_frame(status)==true)
        H.printed,H.rects={},{}
        console.draw(status)
        check("the repaint renders",#H.printed>0)
        check("a clean frame is not needed",
              console.needs_frame(status)==false,
              "needs_frame after draw")
        ---@return string
        console.clock=function() return "12:34:57" end
        check("a clock tick needs a frame again",
              console.needs_frame(status)==true)
        console.draw(status)
        log.info("APP", "gate probe event")
        check("a new log line needs a frame",
              console.needs_frame(status)==true)
        console.draw(status)
        check("idle again after the draw",
              console.needs_frame(status)==false)
        ---@return string
        console.clock=function() return "12:34:58" end
        -- the hooks wrapper must skip the WHOLE draw on a gated frame
        -- (including the clear in the shadowed main.lua) and report it,
        -- so the custom run loop also skips present()
        local real_calls,frame_drawn=0,0
        local hooks=require("launcher.hooks")
        hooks.install({
            ---@return string
            status=function() return status end,
            ---@return nil
            frame_drawn=function() frame_drawn=frame_drawn+1 end,
        })
        local drew
        local hooked=hooks.wrappers.draw(
            ---@return nil
            function()
            real_calls=real_calls+1
            love.graphics.clear(0,0,0,1)
        end)
        -- the clock change is still pending, so the first hooked frame
        -- draws (clear + repaint) and reports true
        drew=hooked()
        check("a changed frame draws and is reported",
              drew==true and real_calls==1 and frame_drawn==1,
              ("drew=%s real=%d drawn=%d"):format(tostring(drew),
                                                   real_calls,frame_drawn))
        drew=hooked()
        drew=hooked()
        check("gated frames skip the clear and the console",
              drew==false and real_calls==1 and frame_drawn==1,
              ("drew=%s real=%d drawn=%d"):format(tostring(drew),
                                                   real_calls,frame_drawn))
        console.invalidate()
        drew=hooked()
        check("a change draws again through the hook",
              drew==true and real_calls==2 and frame_drawn==2,
              ("drew=%s real=%d drawn=%d"):format(tostring(drew),
                                                   real_calls,frame_drawn))
        console.draw(status) -- drain
    end

    -- A wrapper whose construction fails must not claim the hook. Marking
    -- it installed made the failure permanent: verify() only ever re-wrapped
    -- keys it already owned, so that callback stayed raw for the life of
    -- the process.
    do
        H.install();H.reset_modules()
        local hooks=require("launcher.hooks")
        ---@return string
        local function blank_status() return "" end
        hooks.install({status=blank_status})
        ---@return nil
        local real=function() end
        local wrappers=hooks.wrappers
        local failing=0
        -- Replace one wrapper with one that refuses the first time only.
        local original=wrappers.keypressed
        ---@param fn function?
        ---@return function wrapped
        wrappers.keypressed=function(fn)
            failing=failing+1
            if failing==1 then error("wrap refused") end
            return original(fn)
        end
        love.keypressed=real
        check("a failed wrap installs the raw callback",
              rawget(love,"keypressed")==real)
        check("and does not claim the hook",
              hooks.ours.keypressed==nil and hooks.installed.keypressed==false)
        hooks.verify()
        check("verify recovers a hook that failed to wrap earlier",
              failing==2 and hooks.ours.keypressed~=nil
              and rawget(love,"keypressed")==hooks.ours.keypressed)
        wrappers.keypressed=original
    end

    -- ------------------------------------------- the console sink
    -- A line logged in a state that does not draw still reaches the screen.
    -- There is no separate call for it and no kind of line that is treated
    -- differently: every line goes to the state's own record AND to the
    -- console. A payload running in a worker was otherwise invisible - its
    -- lines sat on a channel only a remote client drained, so an operator
    -- watching the screen saw nothing while a run talked steadily.
    do
        local log = require("launcher.log")
        log.owns_console = false
        log.lines = {}
        H.channels[log.SINK] = nil
        log.info("APP", "from a worker")
        check("a state that does not draw keeps no copy of its own",
              #log.lines == 0)
        check("it hands the line to the state that does",
              #(H.channels[log.SINK] or {}) == 1)
        -- And above all it must not have written to the filesystem: the
        -- states that log from a worker are the ones doing timing-sensitive
        -- filesystem work, so a log append would perturb what is being
        -- measured and queue behind the requests it reports on.
        check("and it did not touch the log file",
              (H.log() or ""):find("from a worker", 1, true) == nil)

        log.owns_console = true
        log.lines = {}
        check("draining puts the queued line on the console",
              log.drain_sink() == 1 and #log.lines == 1
              and log.lines[1]:find("from a worker", 1, true) ~= nil)
        check("an empty sink drains nothing", log.drain_sink() == 0)

        -- The state that draws does not queue to itself.
        H.channels[log.SINK] = nil
        log.info("APP", "from main")
        check("a line logged where the console lives is not queued",
              #(H.channels[log.SINK] or {}) == 0)

        -- Bounded: the thread that draws must not be held by a thread that
        -- publishes faster than the screen redraws.
        log.owns_console = false
        for i = 1, 10 do log.info("APP", "line " .. i) end
        log.owns_console = true
        log.lines = {}
        check("a drain takes only its budget", log.drain_sink(4) == 4)
        check("and the rest stay queued for the next frame",
              log.drain_sink(100) == 6)

        -- A build with no channels must still log locally rather than fail.
        local saved = love.thread
        love.thread = nil
        log.owns_console, log.lines = false, {}
        log.info("APP", "nowhere to send it")
        check("with nowhere to hand it, the line is kept locally instead",
              #log.lines == 1)
        check("and draining without channels drains nothing",
              log.drain_sink() == 0)
        love.thread = saved
    end

    -- The operator's requested action is neither a diagnostic failure nor
    -- a successful outcome. Its tag and color are reserved exclusively for
    -- it; routine status uses a quieter informational palette.
    do
        log.owns_console = true
        log.lines = {
            "12:34:56.000  I [FS] STATUS state=positiveWait",
            "12:34:56.005  W [FS] WAITING native workers overdue",
            "12:34:56.010  I [FS] STAGE alias installed",
            "12:34:56.020  S [FS] DONE campaign ended",
            "12:34:56.030  E [FS] HALT uncertain ownership",
            "12:34:56.040  W [OPERATOR] Hold POWER for 12 seconds",
        }
        H.printed = {}
        console.invalidate()
        console.draw("RPC ready")
        local colors = {}
        for _, item in ipairs(H.printed) do
            for _, tag in ipairs({"[FS] STATUS", "[FS] WAITING", "[FS] STAGE",
                                  "[FS] DONE", "[FS] HALT", "[OPERATOR]"}) do
                if item.text:find(tag, 1, true) and item.color then
                    colors[tag] = table.concat(item.color, ",")
                end
            end
        end
        local unique = {}
        for _, shade in pairs(colors) do unique[shade] = true end
        local n = 0
        for _ in pairs(unique) do n = n + 1 end
        check("operator, error, warning, success and info have distinct colors",
              n == 5 and colors["[OPERATOR]"] == "1,0.28,0.04,1" and
              colors["[FS] STATUS"] == colors["[FS] STAGE"])
    end
end
