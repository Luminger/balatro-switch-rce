-- The launcher's native-call surface, exposed to Lua as `love.ffi`.
--
-- Ordinary LuaJIT ffi cdefs, casts, arrays, reads and writes all work on this
-- title. What does NOT work is *calling* a cdata function pointer: this
-- build's lj_vm_ffi_call was linked with no body onto eight bytes of
-- alignment padding, so a cdata call executes an undefined instruction and
-- kills the process. See `docs/luajit-build-defects.md` for the root cause
-- (the VM was generated with DynASM's FFI conditional off while the C library
-- has LJ_HASFFI=1) and for the three sibling defects it causes.
--
-- So native calls go through our own dispatch, rebuilt from SDK gadgets:
--
--   love.ffi.declare(ret, args, addr) -> a plain Lua function  [PRIMARY]
--       Full AAPCS64: up to 8 integer/pointer arguments, up to 8
--       float/double arguments, and a void/integer/pointer/float/double
--       return. This is the interface to use.
--
--   love.ffi.invoke(addr, {args})                             [COMPAT]
--       The old integer-argument-only shape, kept so existing scripts keep
--       working: integer/pointer arguments in, a { raw, int32, int64 } table
--       out. It is now backed by the same full-ABI chain (gp_invoke); the
--       separate <=8-GP bridge it used to call has been deleted. New code
--       should use declare().
--
--   love.ffi.metatype(ctype, mt)
--       ffi.metatype with a guard: every metamethod shape that would reach
--       lj_meta_tailcall is fatal on this build (it branches to address 0),
--       so those are refused with a Lua error. A table __index is allowed,
--       and methods work through it.
--
--   love.ffi.u64_eq(a, b) / love.ffi.u64_is_zero(v)
--       64-bit cdata equality is broken here (equal values compare unequal),
--       so compare through these.
--
-- Everything else on `love.ffi` falls through to the real ffi module, and
-- `love.ffi.raw` is that module.
local ffi_call = require("launcher.native_call")
local M = {}

-- `backend` has the dispatch shape launcher/native_call.lua's gp_invoke
-- provides; the alias is currently spelled in launcher/socket.lua, the other
-- module that takes one as an argument.
---@param love_table table the love table the surface is installed onto
---@param ffi ffilib the real LuaJIT ffi module, reachable afterwards as api.raw
---@param victim any the C victim object the dispatch marshals through
---@param info table resolved image: sdk_base and off
---@param backend? launcher.socket.dispatch defaults to native_call's gp_invoke
---@return love.ffi api the surface, also installed as love_table.ffi
function M.install(love_table, ffi, victim, info, backend)
    assert(love_table and ffi and victim and info and info.sdk_base)
    backend = backend or ffi_call.gp_invoke
    -- The surface indexes through to the real ffi module, so ordinary
    -- cdefs, casts and reads work on it as well as the calls below. The
    -- cast is needed because setmetatable's result is modelled as the
    -- union of the table and the metatable's __index.
    local api = setmetatable({ raw = ffi }, { __index = ffi })
    ---@cast api love.ffi

    -- All-GP convenience: every argument is passed as a pointer-sized
    -- word and the raw 64-bit result comes back. It runs on the same
    -- full-ABI chain as declare(); it is a shorthand for callers that do
    -- not want to spell out a signature, not a separate older bridge.
    ---@param target number absolute address of the callee
    ---@param args integer[] up to eight integer/pointer arguments, in order
    ---@return table? result { raw, int32, int64 }
    ---@return string? reason
    function api.invoke(target, args)
        -- ONE SPELLING, BOTH STATES. A worker publishes this name taking an
        -- argument LIST, and main used to take the arguments loose. The name
        -- was the same, so code written against one state passed a table to
        -- the other, where it became native argument #1 and the marshaller
        -- raised about a pointer - on a path whose caller was waiting for a
        -- reason to be returned, not thrown.
        return backend(ffi, victim, info, target, args or {})
    end

    -- Full-ABI surface. The one-time register snapshot it needs is taken
    -- lazily on the first call, so installing this costs nothing at boot and
    -- an unsupported image still fails in preflight rather than mid-chain.
    ---@param ret string return ctype, or "void"
    ---@param args string[] argument ctypes, in order
    ---@param address number absolute address of the callee
    ---@return function fn a plain Lua function calling through the chain
    ---@return table plan the compiled signature
    function api.declare(ret, args, address)
        return ffi_call.declare(ffi, victim, info, ret, args, address)
    end

    ---@param fn function a callable declare() returned
    ---@return string? description nil when fn was not declared here
    ---@return table? detail addr, plan, ret and args
    function api.describe(fn) return ffi_call.describe(fn) end

    ---@param ctype string the cdecl to attach the metatable to
    ---@param mt table metamethods; tailcalling shapes are refused
    ---@return any ctype the metatype constructor
    function api.metatype(ctype, mt)
        return ffi_call.metatype(ffi, ctype, mt)
    end

    ---@param a any 64-bit cdata
    ---@param b any 64-bit cdata
    ---@return boolean equal
    function api.u64_eq(a, b) return ffi_call.u64_eq(ffi, a, b) end

    ---@param v any 64-bit cdata
    ---@return boolean zero
    function api.u64_is_zero(v) return ffi_call.u64_is_zero(ffi, v) end

    -- Preflight without calling anything, for the status screen and tests.
    ---@return boolean? ok nil when the image is not the one this chain needs
    ---@return string? reason
    function api.native_ready() return ffi_call.preflight(ffi, info) end

    api.ffi_call = ffi_call
    love_table.ffi = api
    return api
end

return M
