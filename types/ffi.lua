---@meta
-- Host-only contract for the LuaJIT FFI surface the launcher uses. Never
-- shipped.
--
-- LuaLS ships its own LuaJIT definitions, but not `ffi.NULL`, and it models
-- every cdata as one opaque type - so a struct pointer whose fields the
-- launcher sets looks like a field injection into `ffi.cdata*`. The classes
-- below give those structures names, which is what makes the field access
-- check meaningful instead of noise.

---@class ffilib
---@field NULL ffi.cdata*
---@field C table

-- A pointer the launcher reads or writes through. Indexing is deliberately
-- declared, because the whole native path is pointer arithmetic.
---@class ffi.cdata*
---@field [integer] any

-- nn::socket sockaddr_in, as launcher/socket_types.lua lays it out: the
-- port is written as two bytes because the wire order is fixed and the
-- field is not aligned for a 16-bit store.
---@class launcher.sockaddr
---@field len integer
---@field family integer
---@field port_hi integer
---@field port_lo integer
---@field addr integer

-- A pollfd pair, one entry per polled descriptor.
---@class launcher.pollfd
---@field fd integer
---@field events integer
---@field revents integer
