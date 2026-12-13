---@param T table test harness
---@param H table test host
---@return nil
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
    ---@return table info stand-in jit.util.funcinfo record
    package.loaded["jit.util"]={funcinfo=function()return {
        addr=tonumber(ffi.cast("uintptr_t",candidate))}end}
    local ok,result,reason=pcall(resolve.resolve,ffi)
    package.loaded["jit.util"]=previous
    check("unknown metadata still rejects foreign code before base reads",
          ok and result==nil and tostring(reason):find("unsupported present code image"))
    check("the refusal names every profile it tried",
          ok and tostring(reason):find("balatro-1.0.1f",1,true)~=nil
          and tostring(reason):find("balatro-1.0.1o",1,true)~=nil)

    -- A profile carrying no main identity anchor could select ANY image.
    -- bases from the wrong offsets, so it must refuse the whole resolve
    -- rather than be tried blind. The ports' registry shipped exactly such a
    -- placeholder (all-zero offsets, present_head = "").
    local offsets=require("launcher.offsets")
    local saved=offsets.profiles
    offsets.profiles={{id="unsignatured",game="x",present=0x1000,mod0=0x8,
                       got_memcpy=0x10,sdk={},expect={present_head=""}}}
    ---@return table info stand-in jit.util.funcinfo record
    package.loaded["jit.util"]={funcinfo=function()return {
        addr=tonumber(ffi.cast("uintptr_t",candidate))}end}
    local ok2,res2,why2=pcall(resolve.resolve,ffi)
    offsets.profiles=saved
    package.loaded["jit.util"]=previous
    check("a profile without a main identity anchor refuses the resolve",
          ok2 and res2==nil and tostring(why2):find("declares no full main identity anchor",1,true)~=nil)

    -- One payload serves every title; only verified code bytes identify the
    -- running image. Save labels are filesystem conventions, not proof.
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
        check("save-root directory remains available for save access",
              balatro.identity==".lovegame")
        local source=assert(io.open("src/lua/launcher/resolve.lua")):read("*a")
        check("game detection never consults a save identity label",
              resolve.identity_conflict==nil
              and not source:find("getIdentity",1,true)
              and source:find("select_profile(ffi, anchor)",1,true)~=nil)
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
        local head=profile.expect.present_head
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
              and registry.by_id("gravity-circuit-japan-v1.0.8").app_id
                  ==0x010030F01AF7E000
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
        local seen,heads,dupe,complete={},{},nil,true
        for _,p in ipairs(registry.profiles) do
            local expect=p.expect or {}
            local head=expect.present_head
            local tail=expect.present_tail
            if not (p.id and p.game and p.identity and p.present and p.got_memcpy
                    and p.sdk and type(head)=="string" and #head==32
                    and type(expect.memcpy_head)=="string" and #expect.memcpy_head==32
                    and (tail==nil or (type(tail)=="string" and #tail==16
                         and type(expect.present_tail_offset)=="number"))) then
                complete=false
            end
            if head then
                local signature=head.."|"..tostring(expect.present_tail_offset or 0)
                                     .."|"..tostring(tail or "")
                if seen[signature] then dupe=signature end
                if heads[head] and (tail==nil or heads[head].tail==nil) then
                    dupe=head.." (shared prefix without a disambiguating tail)"
                end
                seen[signature]=p.id
                heads[head]={tail=tail}
            end
        end
        check("every profile is complete and signed",complete)
        -- Two images may share the first 16 bytes only if their tails at
        -- the first differing instruction distinguish them before base reads.
        check("no two profiles share a full present signature",dupe==nil,dupe)
        check("all three game families and the Japanese edition have profiles",
              registry.by_id("balatro-1.0.1f")~=nil
              and registry.by_id("gravity-circuit-v1.0")~=nil
              and registry.by_id("gravity-circuit-japan-v1.0.8")~=nil
              and registry.by_id("arco-v0+v1.2.0")~=nil)

        local gc=registry.by_id("gravity-circuit-v1.0")
        local update=registry.by_id("gravity-circuit-v1.2.1")
        local japan=registry.by_id("gravity-circuit-japan-v1.0.8")
        check("GC editions share one SDK profile but distinct main identities",
              gc.sdk==update.sdk and gc.sdk==japan.sdk
              and gc.expect.memcpy_head==japan.expect.memcpy_head
              and gc.expect.present_head==japan.expect.present_head
              and gc.expect.present_tail~=japan.expect.present_tail)
    end

    -- The Western and Japanese GC main images have an identical 16-byte
    -- present head at RVAs 0x239360 and 0x239370. Check the first
    -- differing instruction BEFORE deriving a module base from either.
    do
        local registry=require("launcher.offsets")
        local bytes=require("launcher.bytes")
        ---@param profile table one Western or Japanese GC profile
        ---@param tamper boolean? replace the profile's main tail with unknown bytes
        ---@param sdk_tamper boolean? replace the SDK's single identity anchor
        ---@return table? image resolved image on success
        ---@return string? reason refusal when the image is unknown
        local function synthetic(profile,tamper,sdk_tamper)
            local main_storage=ffi.new("uint8_t[?]",profile.got_memcpy+0x3000)
            local sdk_storage=ffi.new("uint8_t[?]",profile.sdk.memcpy+0x3000)
            local main_addr=tonumber(ffi.cast("uintptr_t",main_storage))
            local sdk_addr=tonumber(ffi.cast("uintptr_t",sdk_storage))
            local main=main_addr+(0x1000-main_addr%0x1000)%0x1000
            local sdk=sdk_addr+(0x1000-sdk_addr%0x1000)%0x1000
            local anchor=main+profile.present
            local head=bytes.unhex(profile.expect.present_head)
            local tail=tamper and string.rep("\0",8)
                or bytes.unhex(profile.expect.present_tail)
            ffi.copy(ffi.cast("void*",ffi.cast("uintptr_t",anchor)),head,#head)
            ffi.copy(ffi.cast("void*",ffi.cast("uintptr_t",
                anchor+profile.expect.present_tail_offset)),tail,#tail)
            ffi.cast("uint32_t*",ffi.cast("uintptr_t",main+4))[0]=profile.mod0
            ffi.cast("uint32_t*",ffi.cast("uintptr_t",main+profile.mod0))[0]=0x30444f4d
            ffi.cast("uint32_t*",ffi.cast("uintptr_t",sdk+4))[0]=profile.sdk.mod0
            ffi.cast("uint32_t*",ffi.cast("uintptr_t",sdk+profile.sdk.mod0))[0]=0x30444f4d
            ffi.cast("uint64_t*",ffi.cast("uintptr_t",main+profile.got_memcpy))[0]=
                sdk+profile.sdk.memcpy
            local memcpy=bytes.unhex(profile.expect.memcpy_head)
            ffi.copy(ffi.cast("void*",ffi.cast("uintptr_t",sdk+profile.sdk.memcpy)),
                     memcpy,#memcpy)
            if sdk_tamper then
                ffi.cast("uint8_t*",ffi.cast("uintptr_t",sdk+profile.sdk.memcpy))[0]=0
            end
            local previous=package.loaded["jit.util"]
            ---@return table info synthetic JIT C-function address
            local function funcinfo() return {addr=anchor} end
            package.loaded["jit.util"]={funcinfo=funcinfo}
            local image,why=resolve.resolve(ffi)
            package.loaded["jit.util"]=previous
            return image,why
        end
        local base=registry.by_id("gravity-circuit-v1.0")
        local japan=registry.by_id("gravity-circuit-japan-v1.0.8")
        local b,bwhy=synthetic(base)
        local j,jwhy=synthetic(japan)
        check("Western GC selects its own profile despite Japan's shared head",
              b and b.profile==base.id and b.app_id==base.app_id,bwhy)
        check("Japanese GC selects its own app ID and save contract",
              j and j.profile==japan.id and j.app_id==0x010030F01AF7E000,jwhy)
        local unknown,why=synthetic(japan,true)
        check("a shared head with an unfamiliar tail fails before base reads",
              unknown==nil and tostring(why):find("unsupported present code image",1,true))
        local mixed,mixed_why=synthetic(japan,false,true)
        check("a matching main with an unknown SDK anchor fails centrally",
              mixed==nil and tostring(mixed_why):find("interposed SDK image",1,true))
    end

    -- A selected profile supplies offsets, not a byte signature for every
    -- native entry. Absence or an unresolved SDK is the capability refusal.
    do
        local registry=require("launcher.offsets")
        local info={sdk_base=0x1000,
                    off={svc_close_handle=0x100,fiber_capture=0x200}}
        local ok,why=registry.require(info,{"fiber_capture","svc_close_handle"})
        check("a declared offset family is available without reading code",
              ok==true,why)
        local missing,missing_why=registry.require(info,{"svc_close_handle","save_find"})
        check("an undeclared capability names its missing offset",
              missing==false and tostring(missing_why):find("no save_find offset",1,true))
        local unresolved=registry.require({},{"svc_close_handle"})
        check("an unresolved image cannot supply native offsets",unresolved==false)
    end

    local jank_ffi=require("launcher.jank_ffi")
    local ctrl=jank_ffi.ctrl(ffi,0x200)
    check("VM control block is aligned and retained",ctrl.addr%16==0 and ctrl.buf~=nil)
    check("known-good coroutine tail thunk matches original image",
          jank_ffi.L_SLOT==0x18 and jank_ffi.VT_CALLEE==0x18
          and off.sdk.thunk_ptr==0x8b1ac)
    ---@return string address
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
        ---@param what string garbage collector operation
        ---@return boolean? running state
        collectgarbage=function(what)
            if what=="stop" then running=false events[#events+1]="stop"
            elseif what=="restart" then running=true events[#events+1]="restart"
            else return real_collect(what) end
        end
        ---@param v any victim or thread
        ---@return integer address
        jank_ffi.obj_addr=function(v)
            -- Mimics tostring()'s allocation: a GC step here must be
            -- impossible, i.e. the collector is already stopped.
            events[#events+1]=running and "ALLOC-WITH-GC-RUNNING" or "alloc"
            if type(v)=="thread" then return fake_L end
            return victim_addr
        end
        ---@return nil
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
        ---@param initially_running boolean collector state
        ---@param policy string? GC policy
        ---@return table result and observed states
        local function drive(initially_running, policy)
            local slot=ffi.new("uint64_t[4]")
            local slot_addr=tonumber(ffi.cast("uintptr_t",slot))
            local victim_obj=ffi.new("uint64_t[16]")
            local victim_addr=tonumber(ffi.cast("uintptr_t",victim_obj))
            local events,running={},initially_running
            local real_collect=collectgarbage
            local saved_obj_addr=jank_ffi.obj_addr
            slot[0]=0xcafef00dULL
            ---@param what string garbage collector operation
            ---@return boolean? running state
            collectgarbage=function(what)
                if what=="stop" then running=false events[#events+1]="stop"
                elseif what=="restart" then running=true events[#events+1]="restart"
                elseif what=="isrunning" then return running
                else return real_collect(what) end
            end
            ---@param v any victim or thread
            ---@return integer address
            jank_ffi.obj_addr=function(v)
                events[#events+1]=running and "ALLOC-WITH-GC-RUNNING" or "alloc"
                if type(v)=="thread" then return slot_addr-jank_ffi.L_SLOT end
                return victim_addr
            end
            local borrowed=false
            ---@return nil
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
        ---@param what string garbage collector operation
        ---@return any collector result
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
    ---@return nil
    local facade=require("launcher.native").install(love,ffi,function()end,info,
        ---@param _ any unused ffi
        ---@param _ any unused victim
        ---@param _ any unused image
        ---@param target integer native address
        ---@param args table native arguments
        ---@return table raw result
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
