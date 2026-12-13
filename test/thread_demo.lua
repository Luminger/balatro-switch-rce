-- The native-thread example's orchestration, offline.
--
-- Spawning a kernel thread is hardware-only, so the frame backend and the
-- thread ledger are injected fakes here. The fake ledger EMULATES what a
-- frame does when it runs - the SDK memcpy and a tick store - into the real
-- scratch memory the demo allocated, so the demo's own logic (build one
-- frame per thread at a page-aligned base, spawn all then join all, read
-- each result back, verify, release) is exercised end to end without a
-- console. The actual execution is covered by the emulator gate.
---@param T table test runner
---@param H table harness
---@return nil
return function(T, H)
    local check = T.check

    -- Shared between the fake backend and the fake ledger: the calls each
    -- frame was built with, keyed by the base it was built at, so join can
    -- replay their effect the way a running frame would.
    local frames_by_base = {}

    -- A fake frame backend. build() records the calls and hands back a
    -- layout with two result slots; render() is zero bytes of its size.
    local fake_backend = {
        mode = "direct",
        gadgets = {frame_longjmp = 0x5000, frame_load_table = 0x5100,
                   frame_call4 = 0x5200, frame_save_result = 0x5300,
                   svc_exit_thread = 0x5400, memcpy = 0x5500},
        ---@param opts table
        ---@return table built
        build = function(opts)
            frames_by_base[opts.base] = opts.calls
            return {size = 0x8000, base = opts.base,
                    result_offsets = {0x800, 0x808}, logical_results = {1, 2},
                    steps = 2, calls = #opts.calls}
        end,
        ---@param built table
        ---@return string
        render = function(built) return ("\0"):rep(built.size) end,
    }

    package.loaded["launcher.frames"] = {
        ---@return table backend
        for_image = function() return fake_backend end,
    }

    -- A fake thread ledger whose join replays each frame's calls into the
    -- real scratch memory, so what the demo reads back is what a real frame
    -- would have written: memcpy copies and returns its destination; the
    -- tick call returns an ascending counter.
    local tick = 1000
    ---@param mem table the real launcher.mem instance the demo passes in
    ---@return table ledger
    local function fake_ledger(mem)
        local self = {live = {}, started = 0, joined = 0}
        ---@param base integer
        ---@param label string?
        ---@return table thread
        function self:spawn(base, label)
            self.started = self.started + 1
            local thread = {base = base, label = label}
            self.live[#self.live + 1] = thread
            return thread
        end
        ---@return boolean ok
        function self:join_all()
            for _, thread in ipairs(self.live) do
                local calls = frames_by_base[thread.base]
                -- step 1: memcpy(dest, source, bytes) -> dest
                local dest, source, bytes = calls[1].args[1], calls[1].args[2], calls[1].args[3]
                mem.write(dest, mem.read(source, bytes))
                mem.w64(thread.base + 0x800, dest)
                -- step 2: system_tick() -> an ascending counter
                tick = tick + 7
                mem.w64(thread.base + 0x808, tick)
                self.joined = self.joined + 1
            end
            self.live = {}
            return true
        end
        ---@return table report
        function self:report()
            return {started = self.started, joined = self.joined, failed = 0,
                    outstanding = 0, balanced = self.started == self.joined}
        end
        return self
    end

    local captured = {}
    package.loaded["launcher.threads"] = {
        ---@return table gadgets
        gadgets = function() return {svc_exit_thread = 0x5400, frame_longjmp = 0x5000} end,
        ---@return table native
        bind = function() return {} end,
        ---@return table scheduling
        scheduling = function() return {priority = 20, core = 1, mask = 0x3f} end,
        ---@param native table
        ---@param mem table
        ---@return table ledger
        new = function(native, mem) captured.ledger = fake_ledger(mem); return captured.ledger end,
    }

    local demo = require("launcher.thread_demo")
    local info = {sdk_base = 0x40000000,
                  off = {memcpy = 0x1000, system_tick = 0x2000}}

    local available = demo.available(nil, info)
    check("the demo is available when the backend and calls are present", available)

    -- The native-call surface is never invoked here: the fake ledger stands
    -- in for the console, so declare only needs to return a callable.
    ---@return function
    local function declare() return function() return 0 end end
    local result, why = demo.run(nil, {declare = declare}, info)
    check("the demo runs, spawning and joining every thread", result ~= nil, why)
    if result then
        check("it spawned and joined the demo thread count",
              result.threads == demo.THREADS and captured.ledger.started == demo.THREADS)
        check("it counts two native calls per thread",
              result.calls == demo.THREADS * 2)
        check("every per-thread copy and tick took effect",
              result.copied == true and #result.ticks == demo.THREADS
              and result.ticks[1] > 0 and result.ticks[2] > result.ticks[1])
    end

    -- The refusal path (no backend / undeclared thread gadgets) is covered
    -- in test/frames.lua and test/threads.lua, where for_image and
    -- threads.gadgets are driven directly against real profiles.
    package.loaded["launcher.frames"] = nil
    package.loaded["launcher.threads"] = nil
    package.loaded["launcher.thread_demo"] = nil
end
