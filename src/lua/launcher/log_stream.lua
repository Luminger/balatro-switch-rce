-- The log as it happens, for whoever serves followers.
--
-- WHY THIS EXISTS. A follower wants lines when there are lines, and nothing
-- in between. A line can be logged in any Lua state - main, a worker, a
-- thread a payload started - and the RPC server lives in a worker VM. So
-- every state hands each line it logs straight to a love.thread channel,
-- and the server, which is already awake in its own loop, takes them and
-- writes them to its subscribers. Nobody asks whether there is something
-- new: the side that knows says so.
--
-- NOT THROUGH MAIN. The screen's copy of a worker's line goes through the
-- main thread, which draws it. This path does not: a line published here is
-- with the server whether or not main ever runs again. That is the property
-- a payload needs that works in its own thread - what it said stays
-- readable while main is busy, and after main has wedged.
--
-- WHY A CHANNEL AND NOT SHARED MEMORY. Everything on a timing path in this
-- tree rides shared memory, because a channel takes a lock. A log line is
-- not on a timing path, and a channel is the one primitive that is safe
-- without the native bridge, which is what lets the first lines of a boot
-- be followed at all.
--
-- ONE SEQUENCE, MANY WRITERS. Lines are numbered where they are published,
-- under one lock, so the numbers are a total order over every state and a
-- line's number is fixed before anyone reads it. A missing number is a line
-- that was dropped, which is how a reader tells "nothing new" from "I
-- missed some". The count lives in a channel, so it outlives the server: a
-- replacement RPC worker goes on where the last one stopped.
--
-- ONE CONSUMER. A channel is a queue: an item taken is gone. Exactly one
-- state drains this (the one serving RPC) and fans the lines out to its
-- subscribers.
local M = {}

-- The channel every line crosses.
M.NAME = "launcher_log_stream"
-- Holds one number: how many lines have been published since the title
-- started.
M.COUNTER = "launcher_log_stream_count"
-- Holds one number: the wall time at uptime zero, once the state that keeps
-- the clock knows it.
M.EPOCH = "launcher_log_stream_epoch"

-- Lines the channel may hold before the oldest are dropped.
--
-- The queue grows when nobody drains it - no RPC server yet, or none ever -
-- so it is bounded by the publishers. The bound is generous on purpose: a
-- follower that attaches after boot still gets what a boot said, which is
-- the part worth having and the part that is over before anyone can connect.
---@type integer
M.max = 512

---@param name string
---@return table? channel nil in a state without love.thread
local function channel(name)
    local thread = rawget(_G, "love") and love.thread
    if not (thread and thread.getChannel) then return nil end
    return thread.getChannel(name)
end

-- Hand one line over, from whichever state logged it.
--
-- Never raises: the caller is in the middle of logging, and a logger that
-- can fail is a logger that gets wrapped in pcall at every call site.
---@param at number? uptime the line was captured at; nil from a state with no clock
---@param body string the line without its time: "L [FACILITY] text"
---@return boolean published false in a state with no channel to publish on
function M.publish(at, body)
    local queue, counter = channel(M.NAME), channel(M.COUNTER)
    if not (queue and counter) then return false end
    local captured = at and ("%.3f"):format(at) or ""
    return (pcall(function()
        -- Number and enqueue under the counter's lock, so that the order of
        -- the numbers is the order in the queue whatever states are racing.
        ---@param held table the counter channel, locked
        ---@return nil
        counter:performAtomic(function(held)
            local number = (held:pop() or 0) + 1
            held:push(number)
            queue:push(("%d\t%s\t%s"):format(number, captured, body))
        end)
        -- Trimming here, by the publisher, is what bounds the queue. A
        -- reader cannot do it: the whole point is that there may be none.
        while queue:getCount() > M.max do
            if queue:pop() == nil then break end
        end
    end))
end

-- One line as the server takes it.
---@class launcher.log_stream.item
---@field seq integer the line's number
---@field at number? uptime it was captured at, nil when its state had no clock
---@field body string "L [FACILITY] text"

-- One line as the server serves it: numbered and stamped.
---@class launcher.log_stream.line
---@field seq integer the line's number
---@field text string the line as the console prints it

-- Take what has been published, up to `budget` lines.
---@param budget integer? lines at most this call; 64 by default
---@return launcher.log_stream.item[] items oldest first, empty when nothing is new
function M.drain(budget)
    local queue = channel(M.NAME)
    if not queue then return {} end
    local items = {}
    for _ = 1, (budget or 64) do
        local entry = queue:pop()
        if entry == nil then break end
        local seq, at, body = tostring(entry):match("^(%d+)\t([%d.]*)\t(.*)$")
        items[#items + 1] = {seq = tonumber(seq) or 0, at = tonumber(at),
                             body = body or tostring(entry)}
    end
    return items
end

-- How many lines have been published since the title started.
---@return integer count
function M.count()
    local counter = channel(M.COUNTER)
    return counter and counter:peek() or 0
end

-- Say what the wall time at uptime zero is. Called by the state that keeps
-- the clock, whenever it learns or corrects it, so that whoever stamps a
-- published line prints the time the console prints.
---@param epoch number wall seconds at uptime zero
---@return boolean told false in a state with no channel
function M.set_epoch(epoch)
    local held = channel(M.EPOCH)
    if not held then return false end
    return (pcall(function()
        -- Replaced under the lock: a reader never finds the channel empty
        -- between the old value going and the new one arriving.
        ---@param locked table
        ---@return nil
        held:performAtomic(function(locked)
            locked:clear()
            locked:push(epoch)
        end)
    end))
end

---@return number? epoch wall seconds at uptime zero; nil until it is known
function M.epoch()
    local held = channel(M.EPOCH)
    return held and held:peek() or nil
end

-- Throw away every line held. The count is kept: numbers never run twice.
---@return integer cleared how many lines were discarded
function M.clear()
    local queue = channel(M.NAME)
    if not queue then return 0 end
    local held = queue:getCount()
    queue:clear()
    return held
end

return M
