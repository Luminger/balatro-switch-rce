return function(T,H)
    local check=T.check
    local ffi=require("ffi")
    H.files["version.jkr"]="1.0.1f-FULL\n1.0.1f"
    local resolve=require("launcher.resolve")
    check("reads unshadowed title version",resolve.version()=="1.0.1f-FULL")
    local off=resolve.table_for("1.0.1f-FULL")
    check("exact binary profile and alias",off and
          resolve.table_for("0.9.2i-FULL")==off)
    check("unknown native build is refused",resolve.table_for("9.9.9")==nil)
    H.files["version.jkr"]="different Switch 2 compatibility metadata"
    local candidate=ffi.new("uint8_t[32]")
    local previous=package.loaded["jit.util"]
    package.loaded["jit.util"]={funcinfo=function()return {
        addr=tonumber(ffi.cast("uintptr_t",candidate))}end}
    local ok,result,reason=pcall(resolve.resolve,ffi)
    package.loaded["jit.util"]=previous
    check("unknown metadata still rejects foreign code before base reads",
          ok and result==nil and tostring(reason):find("unsupported present code image"))
    check("the refusal names every profile it tried",
          ok and tostring(reason):find("balatro-1.0.1f",1,true)~=nil
          and tostring(reason):find("balatro-1.0.1o",1,true)~=nil)

    -- A profile carrying no signature would match ANY image and then compute
    -- bases from the wrong offsets, so it must refuse the whole resolve
    -- rather than be tried blind. The ports' registry shipped exactly such a
    -- placeholder (all-zero offsets, present_head = "").
    local offsets=require("launcher.offsets")
    local saved=offsets.profiles
    offsets.profiles={{id="unsignatured",game="x",present=0x1000,mod0=0x8,
                       got_memcpy=0x10,sdk={},expect={present_head=""}}}
    package.loaded["jit.util"]={funcinfo=function()return {
        addr=tonumber(ffi.cast("uintptr_t",candidate))}end}
    local ok2,res2,why2=pcall(resolve.resolve,ffi)
    offsets.profiles=saved
    package.loaded["jit.util"]=previous
    check("a profile without a signature refuses the resolve",
          ok2 and res2==nil and tostring(why2):find("declares no present_head",1,true)~=nil)

    -- One payload serves every title, so the save identity is the only
    -- independent evidence that the code signature picked the right game.
    do
        local registry=require("launcher.offsets")
        local balatro=registry.by_id("balatro-1.0.1f")
        check("one detection line names game, version and launcher build",
              resolve.detection(balatro,"1.0.1f-FULL","deadbeef") ==
              "Balatro 1.0.1f-FULL / launcher deadbeef" and
              resolve.detection(registry.by_id("gravity-circuit-v1.2.1"),
                                nil,"deadbeef") ==
              "Gravity Circuit v1.2.1 / launcher deadbeef" and
              resolve.detection(registry.by_id("arco-v0+v1.2.0"),
                                nil,"deadbeef") ==
              "Arco v0+v1.2.0 / launcher deadbeef")
        check("profiles declare the identity their title sets",
              balatro.identity==".lovegame")

        H.identity=".lovegame"
        check("the matching identity raises no conflict",
              resolve.identity_conflict(balatro)==nil)

        -- A different KNOWN game's identity means the signature collided,
        -- and those offsets must not be used.
        local saved=registry.profiles
        registry.profiles={balatro,{id="other-v1",game="other",
                                    identity=".other",present=0x1000,
                                    expect={present_head="ab"}}}
        H.identity=".other"
        local conflict=resolve.identity_conflict(balatro)
        check("another game's identity refuses the profile",
              conflict~=nil and tostring(conflict):find("belongs to other",1,true)~=nil)

        -- An unknown identity is not evidence of a mismatch: refusing on it
        -- would strand a title the signature and MOD0 gates vouched for.
        H.identity=".something-new"
        check("an unrecognised identity is accepted, not refused",
              resolve.identity_conflict(balatro)==nil)
        registry.profiles=saved
        H.identity=".lovegame"
    end

    -- The resolved image has to carry everything a consumer reads off it.
    -- app_id was declared by every profile and copied by none, so the
    -- per-account save survey refused on every console while its own test
    -- supplied the field by hand.
    do
        local registry=require("launcher.offsets")
        local resolve_mod=require("launcher.resolve")
        local profile=registry.by_id("balatro-1.0.1o")
        local candidate=ffi.new("uint8_t[64]")
        local head=registry.signature and profile.expect.present_head
        -- Plant the profile's own present prologue at the anchor so the
        -- real selection path runs.
        local planted=require("launcher.bytes").unhex(head)
        ffi.copy(candidate,planted,#planted)
        local util=package.loaded["jit.util"]
        ---@return table info a stand-in jit.util.funcinfo record
        local function planted_funcinfo()
            return {addr=tonumber(ffi.cast("uintptr_t",candidate))}
        end
        package.loaded["jit.util"]={funcinfo=planted_funcinfo}
        local image,why=resolve_mod.resolve(ffi)
        package.loaded["jit.util"]=util
        -- The MOD0 checks refuse this fake anchor, which is correct; what
        -- matters here is the field set the registry declares.
        check("every profile declares the app id a save belongs to",
              profile.app_id~=nil
              and registry.by_id("balatro-1.0.1f").app_id~=nil
              and registry.by_id("arco-v0+v1.2.0").app_id~=nil)
        -- The planted anchor passes signature selection and is then
        -- refused by the first base check, which is what should happen:
        -- the gates run in order and a fake anchor never reaches a read.
        check("a planted anchor is refused by the base checks, not the signature",
              image==nil and tostring(why):find("page%-aligned")~=nil)
    end

    -- Registry-wide invariants. One payload ships every profile, so these
    -- hold across games or the wrong image can be selected.
    do
        local registry=require("launcher.offsets")
        local seen,dupe,complete={},nil,true
        for _,p in ipairs(registry.profiles) do
            local head=p.expect and p.expect.present_head
            if not (p.id and p.game and p.identity and p.present and p.got_memcpy
                    and p.sdk and type(head)=="string" and #head==32) then
                complete=false
            end
            if head then
                if seen[head] then dupe=head end
                seen[head]=p.id
            end
        end
        check("every profile is complete and signed",complete)
        -- Two images sharing a signature would make selection ambiguous,
        -- and declared order would silently decide which one wins.
        check("no two profiles share a present signature",dupe==nil,dupe)
        check("all three supported titles have profiles",
              registry.by_id("balatro-1.0.1f")~=nil
              and registry.by_id("gravity-circuit-v1.0")~=nil
              and registry.by_id("arco-v0+v1.2.0")~=nil)

        -- A per-image signature override must not widen any other image's
        -- gate: that is the whole point of keeping it on the profile.
        local gc=registry.by_id("gravity-circuit-v1.0")
        local shared=registry.signature("thunk_ptr")
        local gc_list=registry.signature("thunk_ptr",gc)
        check("the shared thunk_ptr list stays single-encoding",#shared==1)
        check("an overriding profile gets its own list",#gc_list==2
              and gc_list[1]~=shared[1])
        check("the override does not leak into the shared gate",
              registry.accepts("thunk_ptr",shared[1])
              and not registry.accepts("thunk_ptr",gc_list[1]))
        check("and the overriding image refuses the other's encoding",
              registry.accepts("thunk_ptr",gc_list[1],gc)
              and not registry.accepts("thunk_ptr",shared[1],gc))
    end

    -- The one byte gate every per-image feature stands on. Five callers
    -- share it, so its length handling and its variant handling are tested
    -- here rather than five times over.
    do
        local registry=require("launcher.offsets")
        local bytes=require("launcher.bytes")
        local SPAN=0x2000
        local image=ffi.new("uint8_t[?]",SPAN)
        ffi.fill(image,SPAN,0)
        local base=tonumber(ffi.cast("uintptr_t",image))
        -- A key with ONE accepted encoding, and a key with two.
        local one=registry.signature("svc_close_handle")[1]
        local two=registry.signature("fiber_capture")
        local info={sdk_base=base,off={svc_close_handle=0x100,fiber_capture=0x200,
                                       absent_offset=nil}}
        ffi.copy(image+0x100,bytes.unhex(one),#one/2)
        local ok,why=registry.verify(ffi,info,"svc_close_handle")
        check("a matching gate passes",ok==true,why)

        -- The SECOND variant must pass too: a key with alternatives is
        -- checked one-of, and reading only the first would reject it.
        ffi.copy(image+0x200,bytes.unhex(two[2]),#two[2]/2)
        local ok2,_,which=registry.verify(ffi,info,"fiber_capture")
        check("a second accepted encoding passes, and says which",
              ok2==true and which==2)

        -- One wrong byte must fail, including a byte PAST the first
        -- encoding's length - the bug five separate length computations
        -- could have hidden.
        image[0x100+#one/2-1]=0xff
        local bad,bad_why=registry.verify(ffi,info,"svc_close_handle")
        check("a differing trailing byte fails, naming the key and offset",
              bad==false and tostring(bad_why):find("svc_close_handle",1,true)~=nil
              and tostring(bad_why):find("+100",1,true)~=nil)

        local missing,missing_why=registry.verify(ffi,info,"save_find")
        check("a key the image does not declare is refused by name",
              missing==false and tostring(missing_why):find("no save_find offset",1,true)~=nil)
        local unresolved=registry.verify(ffi,{},"svc_close_handle")
        check("an unresolved image is refused",unresolved==false)

        -- verify_all stops at the first disagreement and reports it.
        local all,all_why=registry.verify_all(ffi,info,
            {"fiber_capture","svc_close_handle"})
        check("verify_all reports the first key that disagrees",
              all==false and tostring(all_why):find("svc_close_handle",1,true)~=nil)
    end

    local jank_ffi=require("launcher.jank_ffi")
    local ctrl=jank_ffi.ctrl(ffi,0x200)
    check("VM control block is aligned and retained",ctrl.addr%16==0 and ctrl.buf~=nil)
    check("known-good coroutine tail thunk matches original image",
          jank_ffi.L_SLOT==0x18 and jank_ffi.VT_CALLEE==0x18
          and off.sdk.thunk_ptr==0x8b1ac)
    local f=setmetatable({},{__tostring=function()return "function: 0x1234abcd" end})
    check("C-function object address parsed",jank_ffi.obj_addr(f)==0x1234abcd)

    -- REGRESSION: lua_State+0x18 is gclist, and propagatemark rewrites it for
    -- threads (th->gclist = grayagain). Restoring a snapshot taken before an
    -- allocating step truncated the gray chain and stranded gray objects,
    -- which later faulted in propagatemark. The collector must therefore be
    -- stopped before anything allocates, and must stay stopped across the
    -- whole borrow. This drives call_ptr with a fake victim and watches the
    -- GC mode transitions plus the borrow window itself.
    do
        local slot=ffi.new("uint64_t[4]")
        local slot_addr=tonumber(ffi.cast("uintptr_t",slot))
        local victim_obj=ffi.new("uint64_t[16]")
        local victim_addr=tonumber(ffi.cast("uintptr_t",victim_obj))
        local events,running={},true
        local real_collect=collectgarbage
        local fake_L=slot_addr-jank_ffi.L_SLOT
        local saved_obj_addr=jank_ffi.obj_addr
        local observed_during_borrow=nil
        slot[0]=0xcafef00dULL
        collectgarbage=function(what)
            if what=="stop" then running=false events[#events+1]="stop"
            elseif what=="restart" then running=true events[#events+1]="restart"
            else return real_collect(what) end
        end
        jank_ffi.obj_addr=function(v)
            -- Mimics tostring()'s allocation: a GC step here must be
            -- impossible, i.e. the collector is already stopped.
            events[#events+1]=running and "ALLOC-WITH-GC-RUNNING" or "alloc"
            if type(v)=="thread" then return fake_L end
            return victim_addr
        end
        local probe=setmetatable({},{__call=function()
            observed_during_borrow=tonumber(slot[0])
            events[#events+1]=running and "BORROW-WITH-GC-RUNNING" or "borrow"
        end})
        local fake_ctrl={addr=0x4000}
        local out,why=jank_ffi.call_ptr(ffi,probe,0x99,fake_ctrl)
        collectgarbage=real_collect
        jank_ffi.obj_addr=saved_obj_addr
        check("gclist borrow completed through the thunk",out~=nil,why)
        check("collector is stopped before the first allocation",
              events[1]=="stop")
        local leaked=false
        for _,e in ipairs(events) do
            if e:find("GC%-RUNNING") then leaked=true end
        end
        check("no allocation or borrow runs with the collector live",not leaked,
              table.concat(events,","))
        check("borrow window published the control block",
              observed_during_borrow==0x4000)
        check("borrowed gclist is restored exactly",
              tonumber(slot[0])==0xcafef00d)
        check("collector is restarted exactly once",
              events[#events]=="restart")
    end

    -- The bridge must not override the caller's collector. It stops the GC
    -- for the borrow window only when it was running, and leaves it the way
    -- it found it - otherwise a thread that stopped its GC on purpose (a
    -- racer removing pause jitter) gets it switched back on by its first
    -- native call. Each case drives call_ptr with a fake collector that
    -- tracks its own state, so isrunning answers truthfully.
    do
        local function drive(initially_running, policy)
            local slot=ffi.new("uint64_t[4]")
            local slot_addr=tonumber(ffi.cast("uintptr_t",slot))
            local victim_obj=ffi.new("uint64_t[16]")
            local victim_addr=tonumber(ffi.cast("uintptr_t",victim_obj))
            local events,running={},initially_running
            local real_collect=collectgarbage
            local saved_obj_addr=jank_ffi.obj_addr
            slot[0]=0xcafef00dULL
            collectgarbage=function(what)
                if what=="stop" then running=false events[#events+1]="stop"
                elseif what=="restart" then running=true events[#events+1]="restart"
                elseif what=="isrunning" then return running
                else return real_collect(what) end
            end
            jank_ffi.obj_addr=function(v)
                events[#events+1]=running and "ALLOC-WITH-GC-RUNNING" or "alloc"
                if type(v)=="thread" then return slot_addr-jank_ffi.L_SLOT end
                return victim_addr
            end
            local borrowed=false
            local probe=setmetatable({},{__call=function()
                borrowed=true
                events[#events+1]=running and "BORROW-WITH-GC-RUNNING" or "borrow"
            end})
            local previous=jank_ffi.gc_policy()
            local set_ok,set_why=true,nil
            if policy then set_ok,set_why=jank_ffi.set_gc_policy(policy) end
            local out,why=jank_ffi.call_ptr(ffi,probe,0x99,{addr=0x4000})
            jank_ffi.set_gc_policy(previous)
            collectgarbage=real_collect
            jank_ffi.obj_addr=saved_obj_addr
            local unsafe=false
            for _,e in ipairs(events) do
                if e:find("GC%-RUNNING") then unsafe=true end
            end
            return {out=out,why=why,events=events,running=running,
                    borrowed=borrowed,unsafe=unsafe,slot=tonumber(slot[0]),
                    set_ok=set_ok,set_why=set_why}
        end

        local r=drive(true)
        check("a running collector is stopped for the borrow and restarted",
              r.out~=nil and r.events[1]=="stop" and r.events[#r.events]=="restart"
              and r.running==true and not r.unsafe,table.concat(r.events,","))

        r=drive(false)
        check("a collector the caller stopped is left stopped",
              r.out~=nil and r.running==false,table.concat(r.events,","))
        local touched=false
        for _,e in ipairs(r.events) do
            if e=="stop" or e=="restart" then touched=true end
        end
        check("the bridge does not toggle a collector that was already stopped",
              not touched,table.concat(r.events,","))
        check("the borrow is still protected when the caller owns the GC",
              r.borrowed and not r.unsafe and r.slot==0xcafef00d)

        r=drive(false,"caller")
        check("the caller policy borrows without touching the collector",
              r.set_ok and r.out~=nil and r.running==false and not r.unsafe
              and #r.events==3,table.concat(r.events,","))

        -- The caller policy trusts nothing: a call made with the GC running
        -- would corrupt the heap, so it is refused before anything happens.
        r=drive(true,"caller")
        check("the caller policy refuses a call made with the GC running",
              r.out==nil and tostring(r.why):find("collector is running",1,true)~=nil)
        check("a refused call never borrows and never allocates",
              not r.borrowed and #r.events==0 and r.slot==0xcafef00d)
        check("a refused call leaves the collector as it was",r.running==true)

        check("an unknown GC policy is rejected",
              jank_ffi.set_gc_policy("sometimes")==nil and jank_ffi.gc_policy()=="restore")
        check("the default policy is restore",jank_ffi.gc_policy()=="restore")
    end

    -- A LuaJIT without collectgarbage("isrunning") cannot tell what the
    -- caller wanted. Then "restore" falls back to the original stop and
    -- restart, which is safe for the borrow, and "caller" refuses to be
    -- selected, because it could not check its own precondition.
    do
        local real_collect=collectgarbage
        collectgarbage=function(what)
            if what=="isrunning" then error("bad option 'isrunning'") end
            return real_collect(what)
        end
        package.loaded["launcher.jank_ffi"]=nil
        local old=require("launcher.jank_ffi")
        collectgarbage=real_collect
        package.loaded["launcher.jank_ffi"]=jank_ffi
        check("a LuaJIT without isrunning is detected",old.gc_aware==false)
        local ok,why=old.set_gc_policy("caller")
        check("the caller policy is refused when it cannot be checked",
              ok==nil and tostring(why):find("isrunning",1,true)~=nil)
        check("restore remains the policy there",old.gc_policy()=="restore")
    end

    -- Native frame construction is asserted where the implementation lives:
    -- launcher/native_call.lua is the only native-call chain. Its frame geometry,
    -- argument placement, launder contract and return chain are checked in
    -- test/native_ffi.lua, and replayed instruction by instruction against
    -- the exact images in test/test_ffi_call.py.
    local info={sdk_base=0x10000000,off=off.sdk}

    local seen
    local facade=require("launcher.native").install(love,ffi,function()end,info,
        function(_,_,_,target,args)
            seen={target=target,args=args}
            return {raw=ffi.cast("uint64_t",16),int32=ffi.cast("int32_t",16)}
        end)
    local value=facade.invoke(0x12345678,{2,1,6})
    check("love.ffi invokes native bridge without altering regular ffi",
          value and tonumber(value.int32)==16 and seen.target==0x12345678
          and seen.args[1]==2 and seen.args[3]==6
          and require("ffi")==ffi and facade.new("uint8_t[1]")~=nil)

    local types=require("launcher.socket_types")
    local sa=types.sockaddr_in(9026)
    check("sockaddr layout and port",ffi.sizeof(sa)==16 and sa.family==2
          and sa.port_hi==35 and sa.port_lo==66)
    check("IPv4 conversion is byte-order correct",types.ipv4(0x0100a8c0)=="192.168.0.1")
    -- A 32-bit field is read as 32 bits, never as a masked 64-bit read.
    -- rd64 accumulates into a double, so bytes ABOVE the field decide the
    -- low bits of the result: masking one down returns a confident wrong
    -- number. These two cases differ only in the bytes above the field,
    -- which is what distinguishes the right implementation from the
    -- plausible one.
    do
        local bytes = require("launcher.bytes")
        local quiet = string.char(0x78, 0x56, 0x34, 0x12) .. string.rep("\0", 4)
        local noisy = string.char(0x78, 0x56, 0x34, 0x12) .. string.rep("\xff", 4)
        check("a 32-bit field reads little-endian",
              bytes.rd32(quiet, 0) == 0x12345678)
        check("and reads the same whatever sits above it",
              bytes.rd32(noisy, 0) == 0x12345678)
        check("which a masked 64-bit read does not",
              bytes.rd64(noisy, 0) % 0x100000000 ~= 0x12345678)
        check("it reads at an offset like rd64 does",
              bytes.rd32("\0\0" .. quiet, 2) == 0x12345678)
        check("0xffffffff is read as unsigned",
              bytes.rd32(string.rep("\xff", 4), 0) == 0xffffffff)
        check("a field that runs off the end is refused, not truncated",
              not pcall(bytes.rd32, "abc", 0))
    end

end
