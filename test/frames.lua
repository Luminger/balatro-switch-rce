-- Native worker frame layout.
--
-- A frame is executed at native speed with no interpreter in the loop, so
-- a wrong word is a wild jump rather than an error. The builder produces
-- bytes and nothing else precisely so this can be checked exhaustively
-- offline, and these tests read the layout back word by word.
---@param T table test runner
---@param H table harness
---@return nil
return function(T, H)
    local check = T.check
    local frames = require("launcher.frames")

    local BASE = 0x40000000
    local G = {frame_longjmp = 0x5000, frame_load_table = 0x5100,
               frame_call4 = 0x5200, frame_save_result = 0x5300,
               svc_exit_thread = 0x5400, memcpy = 0x5500}

    ---@param built launcher.frames.built
    ---@param offset integer
    ---@return integer|integer[]|nil
    local function word(built, offset) return built.words[offset] end

    -- ------------------------------------------------------- one call
    local one = frames.build{base = BASE, gadgets = G,
                             calls = {{fn = 0x9000, args = {1, 2, 3, 4},
                                       name = "solo"}}}
    check("a single call is one step", one.steps == 1 and one.calls == 1)

    -- The jump buffer is where longjmp lands: the first table, the first
    -- x0, the entry gadget and the stack to return on.
    check("the jump buffer points at the first table and stack",
          word(one, frames.JB.first_table) == BASE + one.tables_offset
          and word(one, frames.JB.sp) == BASE + one.stack_offset)
    check("the jump buffer enters at load_table with the first argument",
          word(one, frames.JB.entry) == G.frame_load_table
          and word(one, frames.JB.first_x0) == 1)

    -- load_table reads x8 = *table, and call4 fetches the target at
    -- x8 + 0x70 - so the table points at itself + 0x10 and the target
    -- sits 0x80 in. Getting this pair wrong calls a word of our own table.
    local table_at = one.tables_offset
    check("the table points at itself + 0x10",
          word(one, table_at) == BASE + table_at + 0x10)
    check("the call target sits at table + 0x80",
          word(one, table_at + frames.CALL_TARGET) == 0x9000
          and frames.CALL_TARGET == 0x80)

    local arco_gadgets = {}
    for key, value in pairs(G) do arco_gadgets[key] = value end
    arco_gadgets.call_target = 0x78
    local arco = frames.build{base = BASE, gadgets = arco_gadgets,
                              calls = {{fn = 0x9100, args = {1, 2, 3, 4}}}}
    check("an image-specific call4 target slot is honored",
          word(arco, arco.tables_offset + arco_gadgets.call_target) == 0x9100
          and word(arco, arco.tables_offset + frames.CALL_TARGET) == nil)

    local sp = one.stack_offset
    check("arguments 2..4 land in the register frame",
          word(one, sp + frames.SP.arg1) == 2
          and word(one, sp + frames.SP.arg2) == 3
          and word(one, sp + frames.SP.arg3) == 4)
    check("the step returns through call4 then save_result",
          word(one, sp + frames.SP.call4) == G.frame_call4
          and word(one, sp + frames.SP.save) == G.frame_save_result)
    check("the result slot addresses this step's result word",
          word(one, sp + frames.SP.result_slot) == BASE + frames.RESULT)
    check("the result word starts as the sentinel, not zero",
          word(one, frames.RESULT)[1] == frames.SENTINEL[1]
          and word(one, frames.RESULT)[2] == frames.SENTINEL[2])
    check("the last step returns into exit",
          word(one, sp + frames.SP.link) == G.svc_exit_thread)

    -- --------------------------------------------------- a chain of calls
    local many = frames.build{base = BASE, gadgets = G, calls = {
        {fn = 0xa000, args = {1, 0, 0, 0}},
        {fn = 0xb000, args = {2, 0, 0, 0}},
        {fn = 0xc000, args = {3, 0, 0, 0}},
    }}
    check("three calls are three steps", many.steps == 3)

    -- The gadget epilogues pop 0x30 + 0xf0 + 0x20 as they return, which is
    -- exactly one step. The layout depends on that identity, so it is
    -- asserted rather than assumed.
    check("the step stride is what the three epilogues pop",
          0x30 + 0xf0 + 0x20 == frames.STEP)

    local chained = true
    for index = 1, 2 do
        local at = many.stack_offset + (index - 1) * frames.STEP
        local next_table = many.tables_offset + index * frames.TABLE_STRIDE
        if word(many, at + frames.SP.next_table) ~= BASE + next_table
           or word(many, at + frames.SP.link) ~= G.frame_load_table then
            chained = false
        end
    end
    check("each step hands the next its table and returns into load_table",
          chained)
    check("each step loads the NEXT step's first argument",
          word(many, many.stack_offset + frames.SP.next_x0) == 2
          and word(many, many.stack_offset + frames.STEP + frames.SP.next_x0) == 3)
    check("only the final step returns into exit",
          word(many, many.stack_offset + 2 * frames.STEP + frames.SP.link)
              == G.svc_exit_thread)
    check("every step has its own result word",
          many.result_offsets[3] == frames.RESULT + 16
          and #many.result_offsets == 3)

    -- ---------------------------------------------- dynamic arguments
    -- A value the chain cannot know when the frame is built becomes an
    -- extra memcpy step writing into the consuming step's register frame.
    local dynamic = frames.build{base = BASE, gadgets = G, calls = {
        {fn = 0xa000, args = {1, 2, 3, 4}},
        {fn = 0xb000, args = {0x10, {load = 0x7000, width = 8}, 0, 0}},
    }}
    check("a dynamic argument adds a step but not a call",
          dynamic.steps == 3 and dynamic.calls == 2
          and dynamic.step_names[2] == "load")
    local load_sp = dynamic.stack_offset + frames.STEP
    local consumer = dynamic.stack_offset + 2 * frames.STEP
    check("the load copies eight bytes from the named address",
          word(dynamic, load_sp + frames.SP.arg1) == 0x7000
          and word(dynamic, load_sp + frames.SP.arg2) == 8)
    check("and writes into the consuming step's argument slot",
          word(dynamic, dynamic.stack_offset + frames.SP.next_x0)
              == BASE + consumer + frames.SP.arg1)
    check("the logical call still maps to the real step",
          dynamic.logical_results[2] == 3)

    -- Argument 1 is x25, which the PREVIOUS step loads. Because the load
    -- step is inserted ahead of its consumer, even the first call's x25
    -- comes from a step's frame rather than from the jump buffer - and the
    -- jump buffer then feeds the LOAD step instead.
    local first_dynamic = frames.build{base = BASE, gadgets = G, calls = {
        {fn = 0xa000, args = {{load = 0x7000, width = 8}, 0, 0, 0}},
    }}
    -- memcpy(dst, src, 8): src and the count sit in the load step's own
    -- frame, and dst is its x25 - which, for the first step, the jump
    -- buffer supplies.
    local load_frame = first_dynamic.stack_offset
    check("the load step reads the named address, eight bytes of it",
          first_dynamic.steps == 2
          and word(first_dynamic, load_frame + frames.SP.arg1) == 0x7000
          and word(first_dynamic, load_frame + frames.SP.arg2) == 8)
    -- The destination is the slot the consuming step pops as its x25,
    -- which lives in the PRECEDING step's frame - here the load's own.
    check("the load writes into the slot the next step pops as x25",
          word(first_dynamic, frames.JB.first_x0)
              == BASE + load_frame + frames.SP.next_x0)

    -- ------------------------------------------------------- rendering
    local rendered = frames.render(one)
    check("the rendered frame is its declared size",
          #rendered == one.size)
    ---@param at integer
    ---@return integer
    local function read64(at)
        local total = 0
        for i = 8, 1, -1 do total = total * 256 + rendered:byte(at + i) end
        return total
    end
    check("words render little-endian at their offsets",
          read64(frames.JB.entry) == G.frame_load_table
          and read64(one.stack_offset + frames.SP.call4) == G.frame_call4)
    check("the sentinel renders as its two halves",
          read64(frames.RESULT) == frames.SENTINEL[1]
              + frames.SENTINEL[2] * 4294967296)
    check("everything else is zero",
          rendered:sub(1, 8) == string.rep("\0", 8))

    -- --------------------------------------------------------- refusals
    ---@param opts table
    ---@return boolean raised
    local function refuses(opts) return pcall(frames.build, opts) == false end
    check("an unaligned base is refused",
          refuses{base = BASE + 8, gadgets = G, calls = {{fn = 1, args = {0,0,0,0}}}})
    check("a missing gadget is refused", refuses{base = BASE,
          gadgets = {frame_load_table = 1}, calls = {{fn = 1, args = {0,0,0,0}}}})
    check("a call without four arguments is refused",
          refuses{base = BASE, gadgets = G, calls = {{fn = 1, args = {0, 0}}}})
    check("a call without an address is refused",
          refuses{base = BASE, gadgets = G, calls = {{args = {0,0,0,0}}}})
    check("an empty frame is refused", refuses{base = BASE, gadgets = G, calls = {}})
    -- Without memcpy there is no way to perform a load, and silently
    -- dropping it would call with a zero argument.
    local no_memcpy = {}
    for k, v in pairs(G) do no_memcpy[k] = v end
    no_memcpy.memcpy = nil
    check("a dynamic argument without memcpy is refused",
          refuses{base = BASE, gadgets = no_memcpy,
                  calls = {{fn = 1, args = {{load = 0x7000, width = 8}, 0, 0, 0}}}})
    check("a frame larger than its reserved space is refused",
          refuses{base = BASE, gadgets = G, limit = 0x1000,
                  calls = {{fn = 1, args = {0,0,0,0}}}})

    -- ------------------------------------------------- gadget resolution
    -- An image that does not declare the gadgets has no frames, rather
    -- than a chain built from another image's addresses.
    local ffi = require("ffi")
    local registry = require("launcher.offsets")
    local bare = {sdk_base = 0x1000, off = {}}
    local none, none_why = frames.gadgets(ffi, bare)
    check("an image without the frame gadgets is refused",
          none == nil and tostring(none_why):find("frame_longjmp", 1, true))
    local unresolved, unresolved_why = frames.gadgets(ffi, {})
    check("an unresolved image is refused",
          unresolved == nil and tostring(unresolved_why):find("unresolved", 1, true))

    -- Balatro f and Arco declare the same direct frame RVAs. Selection is
    -- central: the builder does not inspect opcodes at those addresses.
    local f = registry.by_id("balatro-1.0.1f")
    local sdk_base = 0x50000000
    local info = {sdk_base = sdk_base, off = f.sdk}
    local backend, backend_why = frames.for_image(ffi, info)
    check("Balatro f selects its declared direct frame backend",
          backend and backend.mode == "direct" and backend.gadgets.call_target == 0x78
          and backend.gadgets.memcpy == sdk_base + f.sdk.memcpy, backend_why)
    local omitted = setmetatable({frame_load_table=false},{__index=f.sdk})
    local unsafe, unsafe_why = frames.for_image(ffi,
        {sdk_base=sdk_base,off=omitted})
    check("a missing direct gadget offset does not fall back to GC",
          unsafe == nil and tostring(unsafe_why):find("frame_load_table", 1, true))

    -- A dynamic argument states its width. A load wider than the field reads
    -- whatever sits above it, and that value is then used AS an argument: a
    -- four-byte length loaded as eight, with a neighbouring flag set, is a
    -- length of 0x100000001 - a four-gigabyte copy at native speed rather
    -- than a wrong answer. So there is no default width.
    do
        local G8 = {}
        for key, value in pairs(G) do G8[key] = value end
        check("a dynamic argument without a width is refused",
              not pcall(frames.build, {base = BASE, gadgets = G8,
                  calls = {{fn = 0xd000, args = {{load = 0x7000}, 0, 0, 0}}}}))
        check("a width that is neither four nor eight is refused",
              not pcall(frames.build, {base = BASE, gadgets = G8,
                  calls = {{fn = 0xd000, args = {{load = 0x7000, width = 2}}}}}))
        local narrow = frames.build{base = BASE, gadgets = G8,
            calls = {{fn = 0xd000, args = {{load = 0x7000, width = 4}, 0, 0, 0}}}}
        -- The load is its own step, ahead of the step that consumes it, so
        -- the length sits in the LOAD step's frame. arg2 is the length, as
        -- the eight-byte case above reads it.
        local load_sp = narrow.stack_offset
        check("a four-byte field is copied as four bytes, not eight",
              word(narrow, load_sp + frames.SP.arg1) == 0x7000
              and word(narrow, load_sp + frames.SP.arg2) == 4)
    end

end
