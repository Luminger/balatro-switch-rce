-- A worked example of the native-thread primitive, shipped by default.
--
-- It is the smallest honest exercise of what frames + raw threads are for:
-- a couple of kernel threads, each running a frame of SDK calls with NO
-- LuaJIT interpreter in the loop, then torn down. Each thread copies a
-- distinct 16-byte pattern into its own buffer with the SDK's memcpy and
-- stamps the generic timer, and the caller verifies both ran - which proves
-- native calls executed on a real thread, not that any particular timing
-- was achieved. It doubles as a runnable demo (over RPC) and the thing the
-- emulator gate actually EXECUTES, rather than merely constructing a frame.
--
-- Nothing here is image-specific: the frame backend, the thread gadgets and
-- memcpy/system_tick all come from the profile resolve.lua selected.
local frames = require("launcher.frames")
local threads = require("launcher.threads")
local mem_module = require("launcher.mem")

local M = {}

-- How many threads the demo spawns, and the per-thread payload size.
M.THREADS = 2
M.COPY_BYTES = 16

---@param n integer
---@return integer aligned up to a page
local function page_up(n) return math.ceil(n / mem_module.PAGE) * mem_module.PAGE end

-- Is this image capable of the demo? Both the frame backend and the raw
-- thread gadgets must be declared, plus memcpy and system_tick to call.
---@param ffi table
---@param info table resolved image
---@return boolean available
---@return string? reason
function M.available(ffi, info)
    local backend, why = frames.for_image(ffi, info)
    if not backend then return false, why end
    local gadgets, tgwhy = threads.gadgets(ffi, info)
    if not gadgets then return false, tgwhy end
    if not (info.off.memcpy and info.off.system_tick) then
        return false, "image declares no memcpy/system_tick to call"
    end
    return true
end

---@class launcher.thread_demo.result
---@field threads integer threads spawned and joined
---@field calls integer native calls executed across all frames
---@field ticks integer[] the generic-timer value each thread read
---@field copied boolean every per-thread copy matched its source

-- Run the demo once. Returns a result, or nil + the stage that failed.
--
-- A caller passes the raw ffi module, the native-call surface (declare) and
-- the resolved image. All scratch memory is released before returning, once
-- every thread has been joined; a thread that does not join keeps its frame
-- and stack anchored and is reported as a failure.
---@param ffi table
---@param call table a launcher.native api: {declare = fun(ret, args, address): function}
---@param info table resolved image
---@return launcher.thread_demo.result? result
---@return string? reason
function M.run(ffi, call, info)
    local backend, why = frames.for_image(ffi, info)
    if not backend then return nil, "frames: " .. tostring(why) end
    local gadgets, tgwhy = threads.gadgets(ffi, info)
    if not gadgets then return nil, "thread gadgets: " .. tostring(tgwhy) end
    if not (info.off.memcpy and info.off.system_tick) then
        return nil, "image declares no memcpy/system_tick"
    end

    local memcpy = info.sdk_base + info.off.memcpy
    local system_tick = info.sdk_base + info.off.system_tick
    -- The frame backend already terminates on svc_exit_thread, the only
    -- exit a raw thread may take, so its gadgets are used as resolved.
    local frame_gadgets = backend.gadgets

    local mem = mem_module.new()
    local native = threads.bind(call, gadgets)
    local scheduling
    scheduling, why = threads.scheduling(native, mem)
    if not scheduling then mem.release(); return nil, "scheduling: " .. tostring(why) end
    local ledger = threads.new(native, mem, gadgets, scheduling)

    -- Build one frame per thread. The frame is non-relocatable, so its size
    -- is learned from a throwaway build, then it is rebuilt at the page it
    -- will actually live on and the rendered bytes are written there.
    local plan = {}
    for index = 1, M.THREADS do
        local source = mem.zeroed(M.COPY_BYTES)
        local dest = mem.zeroed(M.COPY_BYTES)
        local bytes = {}
        for b = 0, M.COPY_BYTES - 1 do bytes[b + 1] = string.char((index * 0x11 + b) % 256) end
        local pattern = table.concat(bytes)
        mem.write(source.address, pattern)
        local calls = {
            {fn = memcpy, args = {dest.address, source.address, M.COPY_BYTES, 0},
             name = "memcpy"},
            {fn = system_tick, args = {0, 0, 0, 0}, name = "tick"},
        }
        local probe = backend.build({base = mem_module.PAGE, gadgets = frame_gadgets,
                                     calls = calls})
        local region = mem.zeroed(page_up(probe.size) + mem_module.PAGE)
        local base = region.address + (mem_module.PAGE - region.address % mem_module.PAGE) % mem_module.PAGE
        local built = backend.build({base = base, gadgets = frame_gadgets, calls = calls,
                                     limit = region.bytes})
        mem.write(base, backend.render(built))
        plan[index] = {base = base, built = built, dest = dest.address,
                       pattern = pattern}
    end

    -- Spawn every thread, then join every thread. Spawning all before
    -- joining any is the point: they run concurrently on the pinned core.
    local spawned = {}
    for index = 1, M.THREADS do
        local thread, spawn_why = ledger:spawn(plan[index].base, "demo" .. index)
        if not thread then
            ledger:join_all()
            mem.release()
            return nil, ("spawn %d: %s"):format(index, tostring(spawn_why))
        end
        spawned[index] = thread
    end
    local ok, join_why = ledger:join_all()
    if not ok then
        -- Threads are still owned; their frames/stacks stay anchored. Do not
        -- release memory the kernel may still be running on.
        return nil, "join: " .. tostring(join_why)
    end

    -- Read what each frame recorded. A logical call's result is at the
    -- physical step the builder mapped it to.
    local ticks, copied = {}, true
    for index = 1, M.THREADS do
        local built = plan[index].built
        local copy_off = built.result_offsets[built.logical_results[1]]
        local tick_off = built.result_offsets[built.logical_results[2]]
        local returned_dest = mem.r64(plan[index].base + copy_off)
        local tick = mem.r64(plan[index].base + tick_off)
        ticks[index] = tick
        if returned_dest ~= plan[index].dest then copied = false end
        if mem.read(plan[index].dest, M.COPY_BYTES) ~= plan[index].pattern then copied = false end
        if tick <= 0 then copied = false end
    end

    local report = ledger:report()
    mem.release()
    if not report.balanced then
        return nil, "ledger did not balance after the demo"
    end
    ---@type launcher.thread_demo.result
    return {threads = report.joined, calls = M.THREADS * 2, ticks = ticks, copied = copied}
end

return M
