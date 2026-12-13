-- launcher.locked_filesystem: every filesystem call behind the cross-thread lock.
--
-- The thing being prevented is a crash, so the checks are about whether
-- the lock is actually taken - a call that slips past it is not a wrong
-- answer, it is a dead console.
---@param T table test harness
---@param H table test host
---@return nil
return function(T, H)
    local locked_filesystem = require("launcher.locked_filesystem")

    ---@return table lock
    local function fake_lock()
        local l = {held = false, calls = 0, refuse = false}
        ---@param f function guarded operation
        ---@param timeout number? lock timeout
        ---@param clock function? clock
        ---@param ... any operation arguments
        ---@return boolean ok
        ---@return any value
        function l:guard(f, timeout, clock, ...)
            self.calls = self.calls + 1
            if self.refuse then return false, "lock timeout: the other thread did not release" end
            self.held = true
            local r = {pcall(f, ...)}
            self.held = false
            if not r[1] then return false, r[2] end
            return true, r[2]
        end
        return l
    end

    ---@param log table call records
    ---@return table filesystem
    ---@return table files
    local function fake_fs(log)
        local files = {}
        return {
            ---@param n string path
            ---@return string? contents
            read = function(n) log[#log+1] = {"read", n} return files[n] end,
            ---@param n string path
            ---@param d string contents
            ---@return boolean written
            write = function(n, d) log[#log+1] = {"write", n, d} files[n] = d return true end,
            ---@param n string path
            ---@param d string contents
            ---@return boolean appended
            append = function(n, d) log[#log+1] = {"append", n} files[n] = (files[n] or "") .. d return true end,
            ---@param n string path
            ---@return boolean removed
            remove = function(n) log[#log+1] = {"remove", n} files[n] = nil return true end,
            ---@param n string path
            ---@return table? file info
            getInfo = function(n) log[#log+1] = {"getInfo", n} return files[n] and {size = #files[n]} end,
            ---@param n string directory path
            ---@return string[] entries
            getDirectoryItems = function(n) log[#log+1] = {"items", n} return {"a", "b"} end,
        }, files
    end

    -- Every call goes through the lock, including reads: the crash is in
    -- PhysFS's bookkeeping, and a read walks what a write is mutating.
    do
        local calls = {}
        local fs = fake_fs(calls)
        local lock = fake_lock()
        local wrapped = locked_filesystem.wrap(fs, lock)

        T.check("write is locked",
                wrapped.write("f.txt", "data") == true and lock.calls == 1)
        T.check("read is locked too",
                wrapped.read("f.txt") == "data" and lock.calls == 2)
        wrapped.append("f.txt", "more")
        wrapped.getInfo("f.txt")
        wrapped.getDirectoryItems("/")
        wrapped.remove("f.txt")
        T.check("append, getInfo, listing and remove are all locked",
                lock.calls == 6)
        T.check("the wrapped call reaches the real filesystem",
                #calls == 6 and calls[1][1] == "write" and calls[6][1] == "remove")
        T.check("arguments cross unchanged",
                calls[1][2] == "f.txt" and calls[1][3] == "data")
    end

    -- A method the wrapper does not know about must be ABSENT rather than
    -- silently forwarded: an unlocked call is the failure being prevented.
    do
        local fs = fake_fs({})
        ---@return string raw handle
        fs.newFile = function() return "raw handle" end
        local wrapped = locked_filesystem.wrap(fs, fake_lock())
        T.check("an unknown method is not exposed unlocked",
                wrapped.newFile == nil)
        T.check("a method the filesystem lacks is not invented",
                ---@return nil
                locked_filesystem.wrap({read = function() end}, fake_lock()).write == nil)
    end

    -- A refused lock must be an ordinary failure, never a silent
    -- unprotected call.
    do
        local calls = {}
        local fs = fake_fs(calls)
        local lock = fake_lock()
        lock.refuse = true
        local wrapped = locked_filesystem.wrap(fs, lock)
        local ok, why = wrapped.write("f.txt", "data")
        T.check("a refused lock fails the call", ok == nil)
        T.check("the reason says the lock timed out",
                tostring(why):find("lock timeout", 1, true) ~= nil)
        T.check("nothing reached the filesystem unprotected", #calls == 0)
        T.check("refusals are counted", wrapped.refused == 1)
    end

    -- An error inside the filesystem is reported, not turned into success.
    do
        local lock = fake_lock()
        local wrapped = locked_filesystem.wrap(
            ---@return nil
            {write = function() error("disk exploded") end}, lock)
        local ok, why = wrapped.write("f", "d")
        T.check("a raising filesystem call is reported",
                ok == nil and tostring(why):find("exploded", 1, true) ~= nil)
        T.check("the lock was still released", lock.held == false)
    end

    -- read-modify-write is not safe just because each step is.
    do
        local calls = {}
        local fs = fake_fs(calls)
        local lock = fake_lock()
        local wrapped = locked_filesystem.wrap(fs, lock)
        fs.write("f.txt", "one")
        local inside
        ---@return string contents
        local ok, value = wrapped:atomic(function()
            inside = lock.held
            local old = fs.read("f.txt")
            fs.write("f.txt", old .. "+two")
            return fs.read("f.txt")
        end)
        T.check("a sequence can be run as one critical section",
                ok == true and value == "one+two")
        T.check("the lock was held for the whole sequence", inside == true)
        T.check("one acquisition covered the sequence", lock.calls == 1)
    end

    T.check("wrapping needs both a filesystem and a lock",
            not pcall(locked_filesystem.wrap, nil, fake_lock())
            and not pcall(locked_filesystem.wrap, {}, nil))

    -- The log writes through whatever filesystem it is given, so it can be
    -- put behind the same lock once a second writer exists.
    do
        local log = require("launcher.log")
        local calls = {}
        local fs = fake_fs(calls)
        log.set_filesystem(fs)
        -- The state that draws is the one that writes the file; elsewhere a
        -- line is handed over instead, so this says which state it is.
        log.claim_console()
        log.info("APP", "hello")
        T.check("the log writes through the installed filesystem",
                #calls > 0 and calls[1][1] == "append")
        log.set_filesystem(nil)
        T.check("clearing it falls back to love.filesystem",
                log.set_filesystem(nil) == false)
    end
end
