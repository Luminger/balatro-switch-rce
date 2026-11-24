-- The thread ledger.
--
-- Every thread started is a kernel object this process owns, and the
-- failure this guards against is arithmetic rather than exotic: ids are
-- handed out in sequence, so a ledger that outlives its caller's slot
-- buffer writes past the end of it. The ops table is injected, so all of
-- it is checkable here, which is where rules like these are worth
-- checking.
---@param T table test runner
---@param H table harness
---@return nil
return function(T, H)
    local check = T.check
    local threads = require("launcher.threads")

    -- A fake kernel: slots are plain numbers, create stores a tagged
    -- pointer, and the script decides what each call returns.
    ---@param script table?
    ---@return table ops
    ---@return table state
    local function fake(script)
        script = script or {}
        local state = {created = {}, joined = {}, stored = {}, next = 0x315e887000}
        local ops = {
            ---@param id integer
            ---@return integer
            slot = function(id) return 0x90000 + (id - 1) * 16 end,
            ---@param slot integer
            ---@param attr integer
            ---@param entry integer
            ---@param arg integer
            ---@return integer
            create = function(slot, attr, entry, arg)
                state.created[#state.created + 1] = {slot = slot, entry = entry, arg = arg}
                if script.create_result and script.create_result ~= 0 then
                    return script.create_result
                end
                state.next = state.next + 0x1000
                state.stored[slot] = state.next + (script.tag or threads.TAG)
                return 0
            end,
            ---@param slot integer
            ---@return integer
            read_slot = function(slot) return state.stored[slot] end,
            ---@param tagged integer
            ---@param retval integer
            ---@return integer
            join = function(tagged, retval)
                state.joined[#state.joined + 1] = tagged
                return script.join_result or 0
            end,
            ---@param masked integer
            ---@return integer
            try_wait = function(masked) return script.finished and 1 or 0 end,
            ---@param masked integer
            ---@param ideal integer
            ---@param mask integer
            ---@return integer
            set_core = function(masked, ideal, mask)
                state.pinned = {masked = masked, ideal = ideal, mask = mask}
                return script.set_core_result or 0
            end,
        }
        return ops, state
    end

    -- ------------------------------------------------------- starting
    local ops, state = fake()
    local ledger = threads.new(ops, 4)
    local one = assert(ledger:start(0x40000000, 0x5000, "worker"))
    check("start passes the frame as the thread argument and longjmp as entry",
          state.created[1].arg == 0x40000000 and state.created[1].entry == 0x5000)
    check("the tagged pointer is kept as create stored it",
          one.tagged % 8 == threads.TAG and one.masked == one.tagged - threads.TAG)
    check("the ledger counts it as live",
          ledger:count() == 1 and select(1, ledger:balanced()) == false)

    -- try_wait and the core mask want the ThreadType, which is the block
    -- without the tag.
    check("polling asks about the masked pointer", ledger:finished(one) == false)
    assert(ledger:pin(one, 3))
    check("pinning uses the masked pointer and a single-core mask",
          state.pinned.masked == one.masked and state.pinned.mask == 8)

    -- join takes the TAGGED value, and afterwards the pointer is dead.
    assert(ledger:join(one))
    check("join hands back the tagged pointer",
          state.joined[1] % 8 == threads.TAG)
    check("a joined thread keeps no pointer to be reused as an identity",
          one.tagged == nil and one.masked == nil and one.joined == true)
    check("and the ledger balances", select(1, ledger:balanced()) == true)

    -- ---------------------------------------------------- slot accounting
    -- Ids are reused once joined, so N concurrent threads need N slots.
    local reuse = threads.new(fake(), 2)
    local a = assert(reuse:start(0x1000, 0x5000))
    local b = assert(reuse:start(0x2000, 0x5000))
    local none, none_why = reuse:start(0x3000, 0x5000)
    check("a ledger refuses to exceed the slots its caller allocated",
          none == nil and tostring(none_why):find("all 2 are in use", 1, true))
    assert(reuse:join(a))
    local c = assert(reuse:start(0x4000, 0x5000))
    check("a joined thread's slot is reused rather than growing the buffer",
          c.id == a.id)
    check("slot addresses stay inside the allocated range",
          c.slot == 0x90000 + (c.id - 1) * 16 and c.id <= 2)

    -- ------------------------------------------------------- refusals
    local failing = threads.new(fake{create_result = 0xdead}, 2)
    local nope, nope_why = failing:start(0x1000, 0x5000)
    check("a failed create is reported and the slot released",
          nope == nil and tostring(nope_why):find("create failed", 1, true)
          and failing.failed == 1 and #failing.free == 2)

    -- A pointer without the tag means the contract changed: join would
    -- refuse it and try_wait would get something misaligned.
    local untagged = threads.new(fake{tag = 0}, 2)
    local wrong, wrong_why = untagged:start(0x1000, 0x5000)
    check("an untagged thread pointer stops the start",
          wrong == nil and tostring(wrong_why):find("lacks the expected tag", 1, true)
          and untagged.failed == 1)

    local foreign = threads.new(fake(), 2)
    local other = threads.new(fake(), 2)
    local owned = assert(other:start(0x1000, 0x5000))
    check("a ledger refuses to join a thread it does not own",
          pcall(foreign.join, foreign, owned) == false)

    -- --------------------------------------------------- losing a thread
    -- A join that fails leaves a thread the kernel may still own. It is
    -- dropped from tracking so a later sweep does not retry it, counted as
    -- lost, and its slot is NOT returned to the pool - handing that slot
    -- to a new thread would let create overwrite a live block.
    local lossy = threads.new(fake{join_result = 0xbad}, 3)
    local x = assert(lossy:start(0x1000, 0x5000, "x"))
    local y = assert(lossy:start(0x2000, 0x5000, "y"))
    local ok, why = lossy:join_all()
    check("join_all reports every failure, not just the first",
          ok == nil and tostring(why):find("x:", 1, true)
          and tostring(why):find("y:", 1, true))
    local report = lossy:report()
    check("lost threads are counted and their slots withheld",
          report.lost == 2 and report.outstanding == 0 and report.free == 1)
    check("and the ledger never looks balanced again",
          report.balanced == false and select(1, lossy:balanced()) == false)

    -- join_all on a healthy ledger clears it.
    local clean = threads.new(fake(), 3)
    assert(clean:start(0x1000, 0x5000))
    assert(clean:start(0x2000, 0x5000))
    check("join_all releases everything it owns",
          clean:join_all() == true and clean:count() == 0
          and select(1, clean:balanced()) == true)
    -- Gadget resolution, gated. An image that does not declare these has no
    -- threads at all: entering a thread at another image's address is not a
    -- failure that returns, it is a wild jump.
    do
        local ffi = require("ffi")
        local offsets = require("launcher.offsets")
        local service = require("launcher.service")
        local profile = offsets.by_id("balatro-1.0.1o")
        local SPAN = 0x5e0000
        local image = ffi.new("uint8_t[?]", SPAN)
        ffi.fill(image, SPAN, 0)
        local sdk_base = tonumber(ffi.cast("uintptr_t", image))
        for _, key in ipairs(threads.GADGET_KEYS) do
            local want = service.unhex(offsets.signature(key)[1])
            ffi.copy(image + profile.sdk[key], want, #want)
        end
        local info = {sdk_base = sdk_base, off = profile.sdk}
        local gadgets = assert(threads.gadgets(ffi, info))
        local all = true
        for _, key in ipairs(threads.GADGET_KEYS) do
            if gadgets[key] ~= sdk_base + profile.sdk[key] then all = false end
        end
        check("every thread gadget resolves to its gated address", all)

        -- One byte wrong is a different image, or the wrong offset.
        local at = image + profile.sdk.thread_create
        at[0] = at[0] + 1
        local refused, why = threads.gadgets(ffi, info)
        check("an altered gadget refuses the whole set", refused == nil
              and tostring(why):find("thread_create", 1, true))
        at[0] = at[0] - 1

        local absent, absent_why = threads.gadgets(ffi, {sdk_base = sdk_base, off = {}})
        check("an image declaring no thread gadgets has no threads",
              absent == nil and absent_why ~= nil)
        check("an unresolved image is refused", threads.gadgets(ffi, nil) == nil)
    end

end
