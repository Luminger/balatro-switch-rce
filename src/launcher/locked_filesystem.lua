-- love.filesystem behind a cross-thread lock.
--
-- Measured on console: main and a worker writing through love.filesystem
-- at the same time kills the process. Each alone is fine - 400 verified
-- write cycles each - but together main died on its 1st iteration and the
-- worker on its 13th, with the abandoned files intact, so the fault is
-- inside PhysFS rather than in the data. See
-- runs/fs-writer-concurrency-20261108T211935Z/analysis.md.
--
-- Every thread that touches the filesystem therefore goes through one of
-- these wrappers, holding the same lock. READS are included: the crash is
-- in PhysFS's own bookkeeping, not in file contents, and a read walks the
-- same structures a concurrent write is mutating.
--
-- A refused lock is reported as an ordinary failure rather than silently
-- proceeding unprotected, because proceeding unprotected is the thing
-- that crashes the console.
local M = {}

-- Acquire parameters applied to every wrapped call. Both are optional,
-- but a wait without a deadline is how a partner that died inside its
-- critical section wedges this thread instead of being reported.
---@class launcher.locked_filesystem.options
---@field timeout number? seconds to wait for the lock; needs a clock to apply
---@field clock? fun(): number monotonic seconds

-- Wrap a filesystem with a lock.
--
-- fs      the real love.filesystem (or any table with the same methods)
-- lock    a launcher.lock instance for THIS thread's party
-- opts    timeout and clock for acquire; both optional, but supplying
--         them is what stops a dead partner wedging this thread
---@param fs table love.filesystem, or any table with the same methods
---@param lock table a launcher.lock instance for THIS thread's party
---@param opts? launcher.locked_filesystem.options
---@return table wrapper the permitted methods, plus atomic, under the lock
function M.wrap(fs, lock, opts)
    assert(fs, "locked_filesystem needs a filesystem")
    assert(lock and lock.guard, "locked_filesystem needs a lock")
    opts = opts or {}
    local timeout, clock = opts.timeout, opts.clock
    -- The wrapped methods are installed below rather than written out, so
    -- the shape is open by construction: the fields are whichever methods
    -- the wrapped filesystem actually offers.
    ---@type table<string, any>
    local self = {lock = lock, fs = fs, refused = 0}

    -- Call one filesystem method under the lock.
    ---@param name string method name on the wrapped filesystem
    ---@return fun(...: any): any, string? call that method under the lock
    local function guarded(name)
        ---@param ... any arguments for the wrapped method
        ---@return any result nil when the lock was refused or the call failed
        ---@return string? reason
        return function(...)
            local args = {...}
            local n = select("#", ...)
            ---@return any result whatever the wrapped method returned
            local ok, result = lock:guard(function()
                return fs[name](unpack(args, 1, n))
            end, timeout, clock)
            if not ok then
                if tostring(result):find("lock timeout", 1, true) then
                    self.refused = self.refused + 1
                end
                return nil, tostring(result)
            end
            return result
        end
    end

    -- Only the methods the FTP server and the log actually use. A method
    -- that is missing here is better than one that silently bypasses the
    -- lock, so the set is explicit rather than a metatable forward.
    for _, name in ipairs({"read", "write", "append", "remove", "getInfo",
                           "getDirectoryItems", "createDirectory"}) do
        if fs[name] then self[name] = guarded(name) end
    end

    -- Run several operations as ONE critical section. A sequence like
    -- "read, modify, write" is not safe just because each step is.
    ---@param f function run with the lock held
    ---@param ... any arguments for f
    ---@return boolean ok false when the lock could not be taken
    ---@return any result f's first result, or the reason it did not run
    function self:atomic(f, ...)
        return lock:guard(f, timeout, clock, ...)
    end

    return self
end

return M
