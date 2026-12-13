-- Read-only/invalid-handle Horizon SVC survey from the *running* Balatro
-- 1.0.1o title. REPL-only: do not put this module in the launcher save.
-- Stub bytes/offsets are from Ghidra nintendo:/balatro-1.0.1o/497fd0ebea2b016c/sdk.
-- Each run makes exactly ONE native call. No title-exit, debug, memory-write,
-- privileged SVC or nonzero-timeout wait is reachable from this allowlist.
local M = {}
local stubs = {
    cpu = {0x10, 0x168ba4, "010200d4c0035fd6"},
    priority = {0x0c, 0x168b5c, "e00f1ff8810100d4e20340f9410000b9ff430091c0035fd6"},
    coremask = {0x0e, 0x168b7c, "e007bfa9c10100d4e30340f9610000b9e30740f9620000f9ff430091c0035fd6"},
    threadid = {0x25, 0x168c74, "e00f1ff8a10400d4e20340f9410000f9ff430091c0035fd6"},
    thread_start_bad = {0x09, 0x168b44, "210100d4c0035fd6"},
    priority_set_bad = {0x0d, 0x168b74, "a10100d4c0035fd6"},
    core_set_bad = {0x0f, 0x168b9c, "e10100d4c0035fd6"},
    shared_map_bad = {0x13, 0x168bbc, "610200d4c0035fd6"},
    shared_unmap_bad = {0x14, 0x168bc4, "810200d4c0035fd6"},
    wait_zero = {0x18, 0x168bf4, "e00f1ff8010300d4e20340f9410000b9ff430091c0035fd6"},
    ipc_buffer_bad = {0x22, 0x168c54, "410400d4c0035fd6"},
    ipc_async_bad = {0x23, 0x168c5c, "e00f1ff8610400d4e20340f9410000b9ff430091c0035fd6"},
    thread_activity_bad = {0x32, 0x168d0c, "410600d4c0035fd6"},
    thread_context_bad = {0x33, 0x168d14, "610600d4c0035fd6"},
    debug_empty = {0x27, 0x168c94, "e10400d4c0035fd6"},
    yield = {0x0b, 0x168b54, "610100d4c0035fd6"},
    addr_wait_mismatch = {0x34, 0x168d1c, "810600d4c0035fd6"},
    addr_signal_empty = {0x35, 0x168d24, "a10600d4c0035fd6"},
    info = {0x29, 0x168ca4, "e00f1ff8210500d4e20340f9410000f9ff430091c0035fd6"},
    memory = {0x06, 0x168b0c, "e10f1ff8c10000d4e20340f9410000b9ff430091c0035fd6"},
    port_missing = {0x1f, 0x168c34, "e00f1ff8e10300d4e20340f9410000b9ff430091c0035fd6"},
    event_signal_bad = {0x11, 0x168bac, "210200d4c0035fd6"},
    event_clear_bad = {0x12, 0x168bb4, "410200d4c0035fd6"},
    handle_close_bad = {0x16, 0x168be4, "c10200d4c0035fd6"},
    signal_reset_bad = {0x17, 0x168bec, "e10200d4c0035fd6"},
    sync_cancel_bad = {0x19, 0x168c0c, "210300d4c0035fd6"},
    ipc_send_bad = {0x21, 0x168c4c, "210400d4c0035fd6"},
}

---@return string[] names every surveyed SVC name
function M.names()
    local out = {}
    for name in pairs(stubs) do out[#out + 1] = name end
    table.sort(out)
    return out
end

---@param name string one SVC name from M.names()
---@return table? outcome
---@return string? reason
function M.run(name)
    local spec = stubs[name]
    if not spec then return "REFUSED: not a non-destructive allowlisted SVC" end
    local launcher = rawget(_G, "__LAUNCHER")
    if not (launcher and launcher.info and launcher.info.version == "1.0.1o-FULL"
            and launcher.info.sdk_base and love and love.ffi
            and type(love.ffi.declare) == "function") then
        return "REFUSED: exact Balatro 1.0.1o native-call profile unavailable"
    end
    local f = love.ffi.raw
    local addr = launcher.info.sdk_base + spec[2]
    local bytes = f.string(f.cast("const char *", addr), #spec[3] / 2)
    ---@param c string one byte
    ---@return string hex
    local function tohex(c) return ("%02x"):format(c:byte()) end
    local actual = bytes:gsub(".", tohex)
    if actual ~= spec[3] then return ("REFUSED: SVC 0x%02x stub bytes differ"):format(spec[1]) end
    local decl = love.ffi.declare
    local rc, extra
    if name == "cpu" then
        local fn = decl("int32_t", {}, addr)
        local core = fn()
        return ("svc=0x%02x core=%d"):format(spec[1], tonumber(core))
    elseif name == "priority" then
        local out = f.new("int32_t[1]", -1)
        local fn = decl("uint32_t", {"int32_t *", "uint32_t"}, addr)
        rc = fn(out, 0xffff8000)
        extra = "priority=" .. tonumber(out[0])
    elseif name == "coremask" then
        local core, mask = f.new("int32_t[1]", -1), f.new("uint64_t[1]", 0)
        local fn = decl("uint32_t", {"int32_t *", "uint64_t *", "uint32_t"}, addr)
        rc = fn(core, mask, 0xffff8000)
        extra = ("core=%d mask=0x%x"):format(tonumber(core[0]), tonumber(mask[0]))
    elseif name == "threadid" then
        local out = f.new("uint64_t[1]", 0)
        local fn = decl("uint32_t", {"uint64_t *", "uint32_t"}, addr)
        rc = fn(out, 0xffff8000)
        extra = "nonzero=" .. tostring(tonumber(out[0]) ~= 0)
    elseif name == "info" then
        local out = f.new("uint64_t[1]", 0)
        local fn = decl("uint32_t", {"uint64_t *", "uint32_t", "uint32_t", "uint64_t"}, addr)
        rc = fn(out, 0, 0xffff8001, 0)
        extra = ("core_mask=0x%x"):format(tonumber(out[0]))
    elseif name == "memory" then
        local info, page = f.new("uint64_t[16]"), f.new("uint32_t[1]", 0)
        local fn = decl("uint32_t", {"void *", "uint32_t *", "uintptr_t"}, addr)
        rc = fn(info, page, f.cast("uintptr_t", info))
        extra = "pageinfo=" .. tonumber(page[0]) -- no ASLR addresses in RPC output
    elseif name == "port_missing" then
        local out = f.new("uint32_t[1]", 0)
        local fn = decl("uint32_t", {"uint32_t *", "const char *"}, addr)
        rc = fn(out, "zzzzz.no")
        -- The SDK stub writes w1 even when x0 reports failure; the output
        -- register is unspecified on that path and is not a live handle.
        extra = tonumber(rc) == 0 and ("handle=" .. tonumber(out[0]))
                or "handle=undefined on error"
    elseif name == "thread_start_bad" then
        rc = decl("uint32_t", {"uint32_t"}, addr)(0)
        extra = "invalid_thread_handle=0"
    elseif name == "priority_set_bad" then
        rc = decl("uint32_t", {"uint32_t", "int32_t"}, addr)(0, 37)
        extra = "invalid_thread_handle=0"
    elseif name == "core_set_bad" then
        rc = decl("uint32_t", {"uint32_t", "int32_t", "uint64_t"}, addr)(0, 0, 1)
        extra = "invalid_thread_handle=0"
    elseif name == "shared_map_bad" then
        rc = decl("uint32_t", {"uint32_t", "uintptr_t", "size_t", "uint32_t"}, addr)(0, 0, 0, 1)
        extra = "invalid_shared_handle=0"
    elseif name == "shared_unmap_bad" then
        rc = decl("uint32_t", {"uint32_t", "uintptr_t", "size_t"}, addr)(0, 0, 0)
        extra = "invalid_shared_handle=0"
    elseif name == "wait_zero" then
        local out, handles = f.new("int32_t[1]", -1), f.new("uint32_t[1]", 0)
        rc = decl("uint32_t", {"int32_t *", "uint32_t *", "int32_t", "int64_t"}, addr)(out, handles, 0, 0)
        extra = "handle_count=0 timeout_ns=0"
    elseif name == "ipc_buffer_bad" then
        rc = decl("uint32_t", {"uintptr_t", "size_t", "uint32_t"}, addr)(0, 0, 0)
        extra = "invalid_handle=0 buffer_size=0"
    elseif name == "ipc_async_bad" then
        local out = f.new("uint32_t[1]", 0)
        rc = decl("uint32_t", {"uint32_t *", "uintptr_t", "size_t", "uint32_t"}, addr)(out, 0, 0, 0)
        extra = "invalid_handle=0 buffer_size=0"
    elseif name == "thread_activity_bad" then
        rc = decl("uint32_t", {"uint32_t", "uint32_t"}, addr)(0, 0)
        extra = "invalid_thread_handle=0"
    elseif name == "thread_context_bad" then
        local out = f.new("uint8_t[1024]")
        rc = decl("uint32_t", {"void *", "uint32_t"}, addr)(out, 0)
        extra = "invalid_thread_handle=0"
    elseif name == "debug_empty" then
        rc = decl("uint32_t", {"const char *", "size_t"}, addr)("", 0)
        extra = "message_length=0"
    elseif name == "yield" then
        decl("void", {"int64_t"}, addr)(0)
        return ("svc=0x%02x returned yield_ns=0"):format(spec[1])
    elseif name == "addr_wait_mismatch" then
        local word = f.new("int32_t[1]", 0)
        rc = decl("uint32_t", {"int32_t *", "uint32_t", "int64_t", "int64_t"}, addr)(word, 2, 1, 0)
        extra = "mismatched_word_unchanged=" .. tostring(tonumber(word[0]) == 0)
    elseif name == "addr_signal_empty" then
        local word = f.new("int32_t[1]", 0)
        rc = decl("uint32_t", {"int32_t *", "uint32_t", "int32_t", "int32_t"}, addr)(word, 0, 0, 0)
        extra = "no_waiters_word_unchanged=" .. tostring(tonumber(word[0]) == 0)
    else
        -- Invalid handle 0: no target object exists to signal, clear, close,
        -- cancel or message; no process, save, network or kernel state mutates.
        local fn = decl("uint32_t", {"uint32_t"}, addr)
        rc = fn(0)
        extra = "invalid_handle=0"
    end
    return ("svc=0x%02x rc=0x%08x %s"):format(spec[1], tonumber(rc), extra)
end

return M
