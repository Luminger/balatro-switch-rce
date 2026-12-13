-- The fallback native-frame constructor: two 64-bit results from one
-- worker-thread jump buffer, with x18 retained from THAT thread. Gadget
-- addresses come from the selected profile, never per-gadget byte reads.
---@param T table
---@return nil
return function(T)
    local check = T.check
    local ffi = require("ffi")
    local offsets = require("launcher.offsets")
    local M = require("launcher.frames_ctx")
    local p = offsets.by_id("gravity-circuit-japan-v1.0.8")
    local sdk = 0x40000000
    local info = {sdk_base = sdk, off = p.sdk}
    local gadgets, why = M.gadgets(ffi, info)
    check("GC context-frame offsets are declared", gadgets ~= nil, why)
    assert(gadgets)
    check("partial ctx_restore is a named profile RVA AFTER x18/x19",
          p.sdk.frame_ctx_partial == p.sdk.ctx_restore + M.CTX_PARTIAL
          and gadgets.partial == sdk + p.sdk.frame_ctx_partial)
    check("SDK memcpy RVA is available for dynamic arguments",
          gadgets.memcpy == sdk + p.sdk.memcpy)
    local backend, backend_why = require("launcher.frames").for_image(ffi, info)
    check("the shared dispatcher chooses the profiled context constructor",
          backend and backend.mode == "context"
          and backend.gadgets.partial == gadgets.partial
          and backend.build == M.build and backend.render == M.render,
          backend_why)
    local no = M.available({off = offsets.by_id("balatro-1.0.1f").sdk})
    check("image without the chain declares no context-frame feature", no == false)
    local omitted = setmetatable({frame_ctx_partial=false},{__index=p.sdk})
    local wrong, wrong_why = M.gadgets(ffi,{sdk_base=sdk,off=omitted})
    check("missing partial entry offset refuses before building a frame",
          wrong == nil and tostring(wrong_why):find("frame_ctx_partial",1,true))

    local base = 0x50000000
    local opts = {base = base, gadgets = gadgets,
                  calls = {{fn = 0x60001000, args = {0x100000007, 5, 7, 9}},
                           {fn = 0x60002000, args = {0x20000000b, 3, 6, 12}}}}
    local built = M.build(opts)
    local w = built.words
    local ctx = built.contexts_offset
    local capture = built.captures_offset
    local pre = built.preamble_offset
    check("two logical calls build two native context steps",
          built.steps == 2 and built.calls == 2 and built.mode == "context")
    check("longjmp enters loader with the first context in x19",
          w[0] == base + ctx
          and w[0x58] == gadgets.frame_ctx_loader
          and w[0x68] == base + pre)
    check("loader and pop_gp give context 1 its result and x2/x3",
          w[pre] == gadgets.fiber_pop_gp
          and w[pre + 0x18] == base + M.RESULT
          and w[pre + 0x20] == base + ctx
          and w[pre + 0x30] == 7 and w[pre + 0x38] == 9
          and w[pre + 0x68] == gadgets.partial)
    check("partial restore takes x0/x1 and target, but NOT x18/x19",
          w[ctx] == 0x100000007 and w[ctx + 8] == 5
          and w[ctx + 0xa8] == 0x60001000
          and w[ctx + 0x90] == M.POISON and w[ctx + 0x98] == M.POISON
          and w[ctx + 0x100] == gadgets.frame_capture64)
    check("capture stores full x0 before returning to loader",
          w[capture + 8] == gadgets.frame_ctx_loader
          and w[capture + 0x28] == base + ctx + M.CONTEXT_STRIDE)
    check("second context is staged after the first capture window",
          w[capture + 0x30] == gadgets.fiber_pop_gp
          and w[capture + 0x48] == base + M.RESULT + 8
          and w[capture + 0x50] == base + ctx + M.CONTEXT_STRIDE
          and w[capture + 0x60] == 6 and w[capture + 0x68] == 12
          and w[capture + 0x98] == gadgets.partial)
    check("final frame exits without re-entering the interpreter",
          w[capture + M.CAPTURE_STRIDE + 8] == gadgets.svc_exit_thread)
    check("each target SP is 16-byte aligned, with headroom below",
          w[ctx + 0xf8] % 16 == 0
          and w[ctx + M.CONTEXT_STRIDE + 0xf8] % 16 == 0
          and capture - pre >= M.HEADROOM)
    check("every result begins with the wide missed-call sentinel",
          w[M.RESULT] == M.POISON and w[M.RESULT + 8] == M.POISON)
    local rendered = M.render(built)
    check("the rendered frame is the declared size", #rendered == built.size)
    check("render preserves all eight sentinel bytes",
          rendered:sub(M.RESULT + 1, M.RESULT + 8)
          == "\x10\x32\x54\x76\x98\xba\xdc\xfe")

    local dynamic = M.build({base = base, gadgets = gadgets,
        calls = {{fn = 0x60001000, args = {1, 2, 3, 4}},
                 {fn = 0x60002000, args = {5, 6, {load = 0x66000000, width = 4}, 8}}}})
    local dw = dynamic.words
    local load_ctx = dynamic.contexts_offset + M.CONTEXT_STRIDE
    local consumer = dynamic.captures_offset + M.CAPTURE_STRIDE + 0x30
    check("a four-byte dynamic argument is its own SDK memcpy step",
          dynamic.steps == 3 and dynamic.calls == 2
          and dw[load_ctx + 0xa8] == gadgets.memcpy
          and dw[load_ctx + 0x10] == M.POISON
          and dw[dynamic.captures_offset + 0x60] == 4)
    check("dynamic x2 copies ONLY four bytes into the consuming pop slot",
          dw[load_ctx] == base + consumer + 0x30
          and dw[consumer + 0x30] == 0
          and dynamic.logical_results[2] == 3)
    local refused = pcall(M.build, {base = base, gadgets = gadgets,
                                    calls = opts.calls, limit = 0x1000})
    check("unreserved memory is refused before a thread can start", refused == false)
end
