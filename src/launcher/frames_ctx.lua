-- Context-frame backend for SDKs without a clean direct call4 epilogue.
--
-- A saved native thread enters through frame_longjmp. Four SDK fragments
-- declared by the selected image profile execute each call without Lua:
--
--   longjmp -> loader -> fiber_pop_gp -> ctx_restore+0x20
--           -> capture64 -> loader -> ... -> svc_exit_thread
--
-- The partial context restore is deliberate. The full gadget overwrites
-- x18, the PLATFORM register, with an image supplied by a DIFFERENT thread.
-- Entering after its x18/x19 load keeps the native thread's own x18, while
-- loader supplies x19 (the result address), pop_gp supplies x2/x3 and the
-- context supplies x0/x1, x21 (callee), x30 and the aligned target SP.
-- capture64 calls x21, stores all 64 bits of x0 into [x19], then restores
-- the next context pointer from the frame. The old GC virtual-call candidate
-- instead truncates x0 to 32 bits and cannot implement this contract.
--
-- Image identification happens once in resolve.lua. Only BUILDING occurs
-- here; the caller must anchor rendered memory until the thread has joined.
local offsets = require("launcher.offsets")
local frames = require("launcher.frames")

local M = {}

M.GADGET_KEYS = {"frame_longjmp", "frame_ctx_loader", "fiber_pop_gp",
                 "ctx_restore", "frame_ctx_partial", "frame_capture64",
                 "svc_exit_thread"}
M.CTX_PARTIAL = 0x20
M.CONTEXT_STRIDE = 0x220
M.PREAMBLE_STRIDE = 0x80
M.CAPTURE_STRIDE = 0x100
M.HEADROOM = 0x10000
M.RESULT = frames.RESULT
M.PAGE = frames.PAGE
M.MAX_STEPS = frames.MAX_STEPS
-- A trap value: x18 and x19 at these context offsets must NOT be loaded.
M.POISON = frames.SENTINEL

---@param n integer
---@return integer aligned
local function page(n) return math.ceil(n / M.PAGE) * M.PAGE end

---@param info table? resolved exact image
---@return boolean available
---@return string? reason why this image cannot build context frames
function M.available(info)
    for _, key in ipairs(M.GADGET_KEYS) do
        if not (info and info.off and type(info.off[key]) == "number") then
            return false, "this image declares no " .. key .. " offset"
        end
    end
    return true
end

-- The partial context-restore entry has its OWN offset in the selected
-- profile; it is not guessed from a different image or searched at runtime.
---@param ffi table
---@param info launcher.resolve.image
---@return table? gadgets absolute SDK addresses
---@return string? reason
function M.gadgets(ffi, info)
    local available, why = offsets.require(info, M.GADGET_KEYS)
    if not available then return nil, why end
    local out = {}
    for _, key in ipairs(M.GADGET_KEYS) do
        out[key] = info.sdk_base + info.off[key]
    end
    out.partial = out.frame_ctx_partial
    if info.off.memcpy then out.memcpy = info.sdk_base + info.off.memcpy end
    return out
end

-- Results, contexts and preamble live below the native stacks. The first
-- capture stack has 64 KiB of downward headroom for the callee; later
-- captures grow upward, so a call can only touch ALREADY consumed frames.
--
-- For step i, the capture gadget reads [S+8] as its LR and [S+0x28]
-- as the NEXT context. The next loader starts with SP=S+0x30, then pop_gp
-- reads its argument slots through S+0x98 before ctx_restore sets SP to
-- the following capture stack. The first loader has a standalone preamble.
---@param opts table {base, gadgets, calls, limit?}
---@return launcher.frames.built layout with context/preamble/capture offsets
function M.build(opts)
    local base = assert(opts.base, "frames_ctx.build needs base")
    local gadgets = assert(opts.gadgets, "frames_ctx.build needs gadgets")
    local calls = assert(opts.calls, "frames_ctx.build needs calls")
    assert(type(base) == "number" and base % M.PAGE == 0,
           "context frame base must be page-aligned")
    for _, key in ipairs(M.GADGET_KEYS) do
        assert(type(gadgets[key]) == "number", "missing gadget address: " .. key)
    end
    assert(type(gadgets.partial) == "number", "missing verified partial ctx_restore")
    assert(#calls > 0, "context frame needs a call")
    local steps, logical, patches = frames.expand(calls, gadgets.memcpy)
    local n = #steps
    assert(n <= M.MAX_STEPS, "too many steps for one context frame")

    local contexts = page(M.RESULT + n * 8)
    local preamble = page(contexts + n * M.CONTEXT_STRIDE)
    local captures = page(preamble + M.PREAMBLE_STRIDE) + M.HEADROOM
    local size = page(captures + n * M.CAPTURE_STRIDE + 0x4000)
    assert(M.RESULT + n * 8 <= contexts
           and contexts + n * M.CONTEXT_STRIDE <= preamble
           and preamble + M.PREAMBLE_STRIDE < captures - M.HEADROOM
           and captures + n * M.CAPTURE_STRIDE < size,
           "context frame regions overlap")
    if opts.limit then assert(size <= opts.limit, "context frame exceeds reserved space") end

    ---@param index integer physical step, 1-based
    ---@return integer relative offset
    local function context(index) return contexts + (index - 1) * M.CONTEXT_STRIDE end
    ---@param index integer physical step, 1-based
    ---@return integer relative offset
    local function capture(index) return captures + (index - 1) * M.CAPTURE_STRIDE end
    -- Step 1 starts at the standalone preamble. Every later preamble is
    -- embedded after the previous capture's 0x30-byte pop window.
    ---@param index integer physical step, 1-based
    ---@return integer relative offset
    local function pre(index)
        return index == 1 and preamble or capture(index - 1) + 0x30
    end

    -- A dynamic argument is written by the preceding memcpy step. The
    -- destination is the ACTUAL slot partial ctx_restore/pop_gp consumes:
    -- x0/x1 in the context, x2/x3 in the preamble. Never copy eight bytes
    -- from a four-byte field without the width the caller declared.
    for _, patch in ipairs(patches) do
        local destination
        if patch.slot <= 2 then
            destination = context(patch.target) + (patch.slot - 1) * 8
        else
            destination = pre(patch.target) + 0x30 + (patch.slot - 3) * 8
        end
        steps[patch.step].args[1] = base + destination
    end

    local words = {}
    ---@param offset integer relative byte offset
    ---@param value integer|integer[] exact word or low/high sentinel halves
    ---@return nil
    local function put(offset, value)
        assert(offset % 8 == 0 and offset + 8 <= size, "frame word out of bounds")
        assert(words[offset] == nil, "frame word overlaps another slot")
        words[offset] = value
    end

    -- The SDK longjmp restores x19 from +0, x30 from +0x58, SP from
    -- +0x68. It does NOT touch x18; loader turns the restored x19 into the
    -- first context pointer before pop_gp prepares x2/x3.
    put(0, base + context(1))
    put(frames.JB.entry, gadgets.frame_ctx_loader)
    put(frames.JB.sp, base + preamble)

    ---@param index integer physical step, 1-based
    ---@return nil
    local function stage(index)
        local step = steps[index]
        local ctx, cap, first = context(index), capture(index), pre(index)
        local result = M.RESULT + (index - 1) * 8
        put(result, M.POISON)
        put(ctx, step.args[1])             -- x0; may be a dynamic destination
        put(ctx + 0x08, step.args[2])       -- x1
        put(ctx + 0x10, M.POISON)           -- x2/x3 MUST come from pop_gp
        put(ctx + 0x90, M.POISON)           -- native thread x18 MUST survive
        put(ctx + 0x98, M.POISON)           -- x19 MUST come from loader
        put(ctx + 0xa8, step.fn)           -- x21: callee pointer
        put(ctx + 0xe8, base + cap + 0x80) -- x29: valid frame-local pointer
        put(ctx + 0xf8, base + cap)        -- target SP, 16-aligned
        put(ctx + 0x100, gadgets.frame_capture64)

        put(first + 0x00, gadgets.fiber_pop_gp) -- loader's x30
        put(first + 0x18, base + result)        -- loader's x19
        put(first + 0x20, base + ctx)           -- pop_gp's x0=context ptr
        put(first + 0x30, step.args[3])        -- pop_gp's x2
        put(first + 0x38, step.args[4])        -- pop_gp's x3
        put(first + 0x60, base + cap + 0x80)   -- pop_gp's x29
        put(first + 0x68, gadgets.partial)     -- pop_gp's x30

        put(cap + 0x08, index < n and gadgets.frame_ctx_loader
                           or gadgets.svc_exit_thread)
        if index < n then put(cap + 0x28, base + context(index + 1)) end
    end
    for i = 1, n do stage(i) end

    local result_offsets, names = {}, {}
    for i, step in ipairs(steps) do
        result_offsets[i] = M.RESULT + (i - 1) * 8
        names[i] = step.name
    end
    return {words = words, base = base, size = size,
            steps = n, calls = #calls, step_names = names,
            result_offsets = result_offsets, logical_results = logical,
            contexts_offset = contexts, preamble_offset = preamble,
            captures_offset = captures, mode = "context"}
end

M.render = frames.render

return M
