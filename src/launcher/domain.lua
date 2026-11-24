-- Domains: one session multiplexing many objects.
--
-- An ordinary session holds one object, so N objects mean N sessions and N
-- kernel handles to own. Converted to a domain, the same session carries
-- object IDs instead - one handle, N ids - and every request names the
-- object it is for.
--
-- That matters here because inspecting saves holds several objects at once:
-- an IFileSystem per account plus an IDirectory per level of its tree. As
-- plain sessions that is a handle per object, each one a kernel resource
-- this process must not lose track of.
--
-- THIS MODULE IS A LEDGER FIRST. Every id it hands out is recorded, it
-- refuses to close what it did not open, and it can say at any moment what
-- it still owns and whether anything is in doubt. An object whose close
-- was uncertain is counted and NOT forgotten, because the server may still
-- hold it: `clean()` is how a caller finds out whether the session can be
-- dropped without leaking.
local service = require("launcher.service")

local M = {}

-- Control command that converts a session; afterwards the reply carries the
-- id of the original object, which becomes the domain's root.
M.CONVERT_TO_DOMAIN = 0
-- Control command 3 reports how large a pointer buffer the server declared,
-- which is the ceiling on any path or other pointer argument sent to it.
M.QUERY_POINTER_BUFFER = 3

---@class launcher.domain
---@field root integer? the original object, after conversion
---@field objects table<integer, integer> object id -> the command that opened it
---@field opened integer
---@field closed integer
---@field uncertain integer closes whose outcome is unknown

-- Wrap an owned session handle.
---@param session table a launcher.service session
---@param handle integer owned session handle
---@return launcher.domain
function M.new(session, handle)
    assert(session and type(handle) == "number", "domain.new needs a session and a handle")
    local self = {session = session, handle = handle, root = nil,
                  objects = {}, opened = 0, closed = 0, uncertain = 0}

    -- Convert the session. The reply is the root object's id; an id of zero
    -- would mean the session is a domain with nothing addressable in it.
    ---@return integer? root
    ---@return string? reason
    function self:convert()
        if self.root then return nil, "this session is already a domain" end
        local reply, why = session.control(self.handle, M.CONVERT_TO_DOMAIN, "", 4)
        if not reply then return nil, "conversion uncertain: " .. tostring(why) end
        if reply.result ~= 0 then
            return nil, "conversion refused: " .. service.describe_result(reply.result)
        end
        if #reply.data < 4 then return nil, "conversion returned no object id" end
        local id = reply.data:byte(1) + reply.data:byte(2) * 256
            + reply.data:byte(3) * 65536 + reply.data:byte(4) * 16777216
        if id == 0 then return nil, "conversion returned object id zero" end
        self.root = id
        return id
    end

    -- The server's pointer buffer size: the ceiling on a path argument.
    ---@return integer? size
    ---@return string? reason
    function self:pointer_buffer()
        local reply, why = session.control(self.handle, M.QUERY_POINTER_BUFFER, "", 4)
        if not reply then return nil, tostring(why) end
        if reply.result ~= 0 then
            return nil, service.describe_result(reply.result)
        end
        return reply.data:byte(1) + reply.data:byte(2) * 256
    end

    -- Send a request to one object.
    ---@param object integer
    ---@param command integer
    ---@param input string?
    ---@param opts table? {data_size, expect_size}
    ---@return table? reply
    ---@return string? reason
    function self:send(object, command, input, opts)
        if not self.root then return nil, "the session is not a domain yet" end
        return session.call_object(self.handle, object, command, input, opts)
    end

    -- Open an object through one of ours, and take ownership of the id.
    ---@param object integer the object to ask
    ---@param command integer
    ---@param input string?
    ---@param opts table?
    ---@return integer? id
    ---@return string? reason
    function self:open(object, command, input, opts)
        local reply, why = self:send(object, command, input, opts)
        if not reply then return nil, why end
        if reply.result ~= 0 then
            return nil, ("command %d refused: %s")
                :format(command, service.describe_result(reply.result))
        end
        if #reply.objects ~= 1 then
            -- A success carrying no object is worse than a refusal: it reads
            -- as progress and leaves nothing to close.
            self.uncertain = self.uncertain + 1
            return nil, ("command %d succeeded but returned %d objects")
                :format(command, #reply.objects)
        end
        local id = reply.objects[1]
        if id == 0 or self.objects[id] then
            self.uncertain = self.uncertain + 1
            return nil, ("command %d returned an unusable object id %d")
                :format(command, id)
        end
        self.objects[id] = command
        self.opened = self.opened + 1
        return id
    end

    ---@param object integer
    ---@return boolean? ok
    ---@return string? reason
    function self:close(object)
        if not self.objects[object] then
            return nil, "this domain did not open that object"
        end
        local ok, why = session.close_object(self.handle, object)
        if not ok then
            -- The server may or may not have released it. The id is dropped
            -- from the owned set, since reusing it is unsafe, and counted
            -- as uncertain so clean() reports the doubt.
            self.objects[object] = nil
            self.uncertain = self.uncertain + 1
            return nil, "close uncertain: " .. tostring(why)
        end
        self.objects[object] = nil
        self.closed = self.closed + 1
        return true
    end

    ---@return boolean? ok
    ---@return string? reason
    function self:close_all()
        local problems = {}
        for id in pairs(self.objects) do
            local ok, why = self:close(id)
            if not ok then problems[#problems + 1] = tostring(why) end
        end
        if #problems > 0 then return nil, table.concat(problems, "; ") end
        return true
    end

    ---@return integer
    function self:count()
        local total = 0
        for _ in pairs(self.objects) do total = total + 1 end
        return total
    end

    -- Nothing owned and nothing in doubt: the session can be dropped.
    ---@return boolean
    function self:clean()
        return self:count() == 0 and self.uncertain == 0
    end

    return self
end

return M
