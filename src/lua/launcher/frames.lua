-- Native worker frames: a sequence of SDK calls, as data.
--
-- A frame is the saved register state of a thread whose entry point is the
-- SDK's longjmp. Execution then walks a chain of such states with no
-- interpreter anywhere in the loop:
--
--     longjmp -> load_table -> call4 -> save_result -> load_table -> ... -> exit
--
-- WHY THIS EXISTS. A native call through the launcher's bridge costs about
-- 43 us, and that is a floor rather than an overhead: roughly 20 us to
-- build the fiber frame and 22 us for the chain itself, which is what buys
-- arbitrary x0-x7, d0-d7 and a captured 64-bit return on a VM whose FFI
-- call path was built out. No amount of caching removes it, and it is paid
-- by things that should be nearly free - a `dmb ish` is one instruction,
-- and we pay 43 us to reach it. A frame thread runs its whole sequence at
-- native speed with real nanosecond sleeps; the orchestrator only builds
-- the frame and joins the thread, neither of which is on the timing path.
--
-- HOW THE CHAIN SEQUENCES ITSELF. Each step owns a 0x140-byte register
-- frame and a 0x100-byte dispatch table. The gadgets are ordinary function
-- epilogues, so each one pops the NEXT step's state off the current step's
-- frame as it returns:
--
--   load_table    x8 = *table; pops x21 (next table), x20/x19 (arguments
--                 2 and 3), x30 = call4; sp += 0x30
--   call4         calls (*(x8 + 0x70))(x25, x21, x20, x19), then pops
--                 x19 (result slot), x21 (next table), x25 (next x0),
--                 x30 = save_result; sp += 0xf0
--   save_result   *x19 = x0; pops x30 = load_table (or exit); sp += 0x20
--
-- 0x30 + 0xf0 + 0x20 = 0x140, exactly one step, which is why the chain
-- advances without anything counting steps. That identity is checked by a
-- test, because it is the arithmetic the whole layout rests on.
--
-- THIS MODULE BUILDS BYTES AND NOTHING ELSE: no ffi, no threads, no
-- console. That is deliberate. The layout has to be right before anything
-- executes it, a wrong word here is a wild jump at native speed, and
-- offline is the only place it can be checked exhaustively.
local offsets = require("launcher.offsets")

local M = {}

-- The gadget addresses a frame is assembled from, and the thread
-- lifecycle calls that run it. Named as the profile names them.
M.GADGET_KEYS = { "frame_longjmp", "frame_load_table", "frame_call4",
                  "frame_save_result", "svc_exit_thread" }

M.PAGE = 4096
M.STEP = 0x140            -- bytes of register frame per step
M.RESULT = 0x800          -- result array, one uint64 per step
M.TABLE_STRIDE = 0x100    -- dispatch table per step
M.CALL_TARGET = 0x80      -- within a table; call4 reads x8+0x70
M.SENTINEL = {0x76543210, 0xfedcba98}   -- lo, hi: "not stored yet"
M.MAX_STEPS = 4096

-- Register-frame offsets, relative to a step's own stack pointer. Named
-- for what the chain does with them rather than for the register, because
-- the register is an implementation detail of the epilogue.
M.SP = {
    call4       = 0x08,   -- x30 for load_table's ret
    arg1        = 0x10,   -- x21 at call4 entry
    arg2        = 0x20,   -- x20
    arg3        = 0x28,   -- x19
    save        = 0xd8,   -- x30 for call4's ret
    next_x0     = 0xe8,   -- x25 for the NEXT call
    next_table  = 0x108,  -- x21 for the next load_table
    result_slot = 0x118,  -- x19, where save_result stores
    link        = 0x128,  -- x30 for save_result's ret
}

-- Jump-buffer offsets. longjmp restores the whole callee-saved set; only
-- these four need a value, the rest stay zero.
M.JB = {
    first_table = 0x10,   -- x21
    first_x0    = 0x30,   -- x25
    entry       = 0x58,   -- the PC longjmp returns to: load_table
    sp          = 0x68,   -- the stack it returns on
}

---@class launcher.frames.call
---@field fn integer absolute address to call
---@field args table four arguments; an entry may be {load = address, width = 4|8}
---@field name string? for the step listing

---@class launcher.frames.built
---@field words table<integer, integer|integer[]> offset -> value, sparse
---@field size integer
---@field base integer
---@field steps integer physical steps, including loads
---@field calls integer logical calls the caller asked for
---@field step_names string[]
---@field result_offsets integer[] one per physical step
---@field logical_results integer[] physical step index per logical call
---@field tables_offset integer
---@field stack_offset integer

---@param n integer
---@return integer
local function align_page(n)
    return math.ceil(n / M.PAGE) * M.PAGE
end

-- Resolve addresses from the profile selected centrally by resolve.lua.
-- An image that does not declare them has no native frames; no code bytes
-- are read here because image identity was checked once at resolution.
---@param ffi table
---@param info table resolved image
---@return table? gadgets absolute addresses by key, plus memcpy
---@return string? reason
function M.gadgets(ffi, info)
    if not (info and info.sdk_base and info.off) then
        return nil, "unresolved image"
    end
    local ok, why = offsets.require(info, M.GADGET_KEYS)
    if not ok then return nil, why end
    local out = {}
    for _, key in ipairs(M.GADGET_KEYS) do
        out[key] = info.sdk_base + info.off[key]
    end
    -- Some SDK builds load the dispatch target from a different slot in
    -- the table. The profile stores the effective offset after the table's
    -- self pointer, so frames can keep one layout builder for every image.
    out.call_target = info.off.frame_call_target or M.CALL_TARGET
    -- memcpy is only needed for dynamic arguments. Without its profile
    -- offset build() refuses those calls rather than silently dropping them.
    if info.off.memcpy then out.memcpy = info.sdk_base + info.off.memcpy end
    return out
end

-- Expand the caller's logical calls into physical steps.
--
-- An argument may be {load = <address>}, meaning "read the 8-byte value at
-- this address when the chain gets here". That is how a sequence uses
-- something it cannot know when the frame is built - a handle an earlier
-- step produced, a word another thread wrote. It becomes an extra memcpy
-- step that writes into the register frame of the step that consumes it,
-- so the cost is one more SDK call and no interpretation.
---@param calls launcher.frames.call[]
---@param memcpy integer? address of memcpy, for dynamic arguments
---@return table steps
---@return integer[] logical physical index per logical call
---@return table patches
local function expand(calls, memcpy)
    local steps, logical, patches = {}, {}, {}
    for index, call in ipairs(calls) do
        assert(type(call.fn) == "number" and call.fn > 0,
               "call " .. index .. " has no function address")
        assert(type(call.args) == "table" and #call.args == 4,
               "call " .. index .. " must have exactly four arguments")
        local loads = {}
        for slot, argument in ipairs(call.args) do
            if type(argument) == "table" then
                assert(type(argument.load) == "number" and argument.load > 0
                       and argument.load % 4 == 0,
                       "a dynamic argument needs an aligned address")
                -- The width is STATED, never assumed, and there is no
                -- default. A load wider than the field reads whatever sits
                -- above it, and the value it produces is then used as an
                -- argument: a four-byte length field loaded as eight bytes,
                -- with a neighbouring flag set to 1, becomes a length of
                -- 0x100000001. At native speed that is a four-gigabyte copy
                -- rather than a wrong answer, so the caller says how wide
                -- its field is.
                assert(argument.width == 4 or argument.width == 8,
                       "a dynamic argument needs width = 4 or width = 8")
                assert(memcpy, "dynamic arguments need the memcpy gadget")
                loads[#loads + 1] = {step = #steps + 1, slot = slot}
                steps[#steps + 1] = {fn = memcpy, name = "load",
                                     args = {0, argument.load, argument.width, 0}}
            end
        end
        local target = #steps + 1
        for _, load in ipairs(loads) do
            load.target = target
            patches[#patches + 1] = load
        end
        logical[#logical + 1] = target
        local resolved = {}
        for i = 1, 4 do
            resolved[i] = type(call.args[i]) == "table" and 0 or call.args[i]
        end
        steps[#steps + 1] = {fn = call.fn, name = call.name or ("call" .. index),
                             args = resolved}
    end
    return steps, logical, patches
end

-- One logical-call expander for both the direct and context frame backends.
-- Dynamic loads must have identical width and result-index semantics.
M.expand = expand

-- Build the frame.
--
-- `base` is where the frame will live. Every pointer inside it is
-- absolute, so a frame is NOT relocatable and must be written at the
-- address it was built for.
---@param opts table {base, gadgets, calls, limit?}
---@return launcher.frames.built
function M.build(opts)
    local base = assert(opts.base, "frames.build needs a base address")
    local gadgets = assert(opts.gadgets, "frames.build needs the gadget table")
    local calls = assert(opts.calls, "frames.build needs calls")
    assert(base % M.PAGE == 0, "frame base must be page-aligned")
    assert(#calls >= 1, "a frame needs at least one call")
    for _, key in ipairs(M.GADGET_KEYS) do
        assert(type(gadgets[key]) == "number", "missing gadget address: " .. key)
    end

    local steps, logical, patches = expand(calls, gadgets.memcpy)
    assert(#steps <= M.MAX_STEPS, "too many steps for one frame")
    local count = #steps

    -- Results first, because they are read back most often and a fixed
    -- offset keeps that read simple; then the tables; then the stacks,
    -- with headroom beyond the last so a callee writing below its own
    -- frame cannot reach the tables.
    local tables = align_page(M.RESULT + count * 8)
    local stack = align_page(tables + count * M.TABLE_STRIDE) + 0x10000
    local size = align_page(stack + count * M.STEP + 0x4000)
    assert(M.RESULT + count * 8 <= tables
           and tables + count * M.TABLE_STRIDE <= stack
           and stack + count * M.STEP < size,
           "frame regions overlap")
    if opts.limit then
        assert(size <= opts.limit, "frame exceeds its reserved space")
    end

    -- A dynamic argument writes into the register frame of the step that
    -- consumes it. Argument 1 is special: it is x25, loaded by the
    -- PREVIOUS step, or by the jump buffer for the first step.
    for _, patch in ipairs(patches) do
        local destination
        if patch.slot == 1 then
            -- Argument 1 is x25, which the PREVIOUS step loads. A load
            -- step is always inserted ahead of the step that consumes it,
            -- so the consumer is never the first step and x25 never comes
            -- from the jump buffer here. Stated rather than assumed,
            -- because expansion changing would silently aim this write at
            -- the wrong frame.
            assert(patch.target >= 2,
                   "a load step must precede the step that consumes it")
            destination = stack + (patch.target - 2) * M.STEP + M.SP.next_x0
        else
            destination = stack + (patch.target - 1) * M.STEP
                + ({M.SP.arg1, M.SP.arg2, M.SP.arg3})[patch.slot - 1]
        end
        steps[patch.step].args[1] = base + destination
    end

    local frame = {}
    ---@param offset integer
    ---@param value integer|integer[]
    ---@return nil
    local function put(offset, value)
        assert(offset % 8 == 0 and offset + 8 <= size,
               "frame write out of range at " .. offset)
        frame[offset] = value
    end

    put(M.JB.first_table, base + tables)
    put(M.JB.first_x0, steps[1].args[1])
    put(M.JB.entry, gadgets.frame_load_table)
    put(M.JB.sp, base + stack)

    for index, step in ipairs(steps) do
        local table_at = tables + (index - 1) * M.TABLE_STRIDE
        local sp = stack + (index - 1) * M.STEP
        -- load_table sets x8 from the table's self pointer; call4's target
        -- slot is image-specific because SDK builds use different LDR offsets.
        put(table_at, base + table_at + 0x10)
        put(table_at + (gadgets.call_target or M.CALL_TARGET), step.fn)
        put(M.RESULT + (index - 1) * 8, M.SENTINEL)

        put(sp + M.SP.call4, gadgets.frame_call4)
        put(sp + M.SP.arg1, step.args[2])
        put(sp + M.SP.arg2, step.args[3])
        put(sp + M.SP.arg3, step.args[4])
        put(sp + M.SP.save, gadgets.frame_save_result)
        put(sp + M.SP.result_slot, base + M.RESULT + (index - 1) * 8)
        if index < count then
            put(sp + M.SP.next_table, base + tables + index * M.TABLE_STRIDE)
            put(sp + M.SP.next_x0, steps[index + 1].args[1])
            put(sp + M.SP.link, gadgets.frame_load_table)
        else
            -- The last step returns into exit, carrying its result in x0.
            put(sp + M.SP.link, gadgets.svc_exit_thread)
        end
    end

    local result_offsets = {}
    for i = 1, count do result_offsets[i] = M.RESULT + (i - 1) * 8 end

    local names = {}
    for i, step in ipairs(steps) do names[i] = step.name end

    return {
        words = frame, size = size, base = base,
        steps = count, calls = #calls, step_names = names,
        result_offsets = result_offsets, logical_results = logical,
        tables_offset = tables, stack_offset = stack,
    }
end

-- Render a built frame into a flat byte string.
--
-- Separate from build() so the layout can be checked without producing
-- bytes, and so a caller with memory already mapped can write the sparse
-- words straight into it rather than materialising a copy.
---@param built launcher.frames.built
---@return string
function M.render(built)
    local out = {}
    for _ = 0, built.size - 1, 8 do out[#out + 1] = "\0\0\0\0\0\0\0\0" end
    for offset, value in pairs(built.words) do
        local lo, hi
        if type(value) == "table" then
            lo, hi = value[1], value[2]
        else
            lo = value % 4294967296
            hi = math.floor(value / 4294967296)
        end
        local word = {}
        for i = 0, 3 do word[i + 1] = string.char(math.floor(lo / 2 ^ (8 * i)) % 256) end
        for i = 0, 3 do word[i + 5] = string.char(math.floor(hi / 2 ^ (8 * i)) % 256) end
        out[offset / 8 + 1] = table.concat(word)
    end
    return table.concat(out)
end

-- Choose by declared profile offsets, not title name. A profile that
-- declares the direct backend but omits a required offset must refuse; it
-- may not silently fall through. This selects a constructor, not proof
-- that its native thread has run on a console.
---@param ffi table
---@param info launcher.resolve.image
---@return table? backend {mode, gadgets, build, render}
---@return string? reason
function M.for_image(ffi, info)
    if not (info and info.off) then return nil, "frame image is unresolved" end
    if info.off.frame_call4 then
        local gadgets, why = M.gadgets(ffi, info)
        if not gadgets then return nil, why end
        return {mode = "direct", gadgets = gadgets,
                build = M.build, render = M.render}
    end
    if info.off.frame_ctx_loader or info.off.frame_capture64 then
        local context = require("launcher.frames_ctx")
        local gadgets, why = context.gadgets(ffi, info)
        if not gadgets then return nil, why end
        return {mode = "context", gadgets = gadgets,
                build = context.build, render = context.render}
    end
    return nil, "this image declares neither frame call backend"
end

return M
