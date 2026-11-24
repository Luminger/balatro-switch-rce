-- Service construction, shared by the main thread and by worker threads.
--
-- The RPC and FTP servers are built from exactly the same modules wherever
-- they run; only their *wiring* differs. Before this module that wiring
-- lived inline in app.lua's start_network and was duplicated, by hand, in
-- each worker experiment payload - so the worker paths were untestable and
-- drifted from main.
--
-- Everything here takes its dependencies as arguments: no love.*, no
-- require of the transport modules, no globals. A worker VM has no
-- love.timer and no love.graphics; the main thread has both. That
-- difference belongs to the caller, not to the service wiring.
--
-- Offline tests exercise this module with fake socket/rpc/ftp modules, so
-- the logic that runs inside a worker is covered by the harness. Only the
-- thread spawn itself stays hardware-only.
local M = {}

-- The ports every client expects. Workers bind these, not alternates: a
-- worker service REPLACES its main-thread counterpart rather than sitting
-- beside it.
M.PORTS = {rpc = 9026, ftp = 5000, pasv = 5001}

-- Build a socket adapter.
--
-- deps.initialized tells the adapter the process-global nifm/bsd:u state
-- is already up. A worker must set it: the init runs once per PROCESS on
-- the main thread, and re-running it from a second thread is not something
-- this port has been shown to tolerate.
function M.adapter(deps)
    assert(type(deps) == "table", "services.adapter needs a deps table")
    local socket = assert(deps.socket, "no socket module")
    local self = socket.new(assert(deps.ffi, "no ffi"),
                            assert(deps.victim, "no C victim function"),
                            assert(deps.info, "no resolved image info"),
                            deps.dispatch)
    if deps.initialized then
        -- Adopt the process-global network state instead of initializing.
        self.initialized = true
        self.ip = deps.ip or self.ip
    end
    return self
end

-- Bind several listeners as one unit.
--
-- All-or-nothing: a partial bind leaks the sockets that did succeed, and a
-- leaked listener holds its port until the process actually restarts, so a
-- failure here closes everything it opened before returning.
--
-- specs: array of {name=..., port=..., backlog=...}
-- returns fds (name -> fd), order (array of fds) | nil, error
function M.bind(adapter, specs)
    assert(adapter and type(specs) == "table", "services.bind needs an adapter and specs")
    local fds, order = {}, {}
    for _, spec in ipairs(specs) do
        local name = assert(spec.name, "listener spec without a name")
        local fd, why = adapter:listener(assert(spec.port, "listener spec without a port"),
                                         spec.backlog)
        if not fd then
            for i = #order, 1, -1 do pcall(adapter.close, adapter, order[i]) end
            return nil, ("%s listener: %s"):format(name, tostring(why))
        end
        fds[name], order[#order + 1] = fd, fd
    end
    return fds, order
end

-- Close a bound set. Safe to call twice and safe on a partial set: a
-- teardown path runs when something has already gone wrong, so it must not
-- be able to raise.
function M.unbind(adapter, order)
    if not (adapter and order) then return end
    for i = #order, 1, -1 do
        if order[i] then pcall(adapter.close, adapter, order[i]) end
    end
end

-- Construct the RPC server.
--
-- opts carries everything environment-specific: the clock (love.timer on
-- main, os.clock in a worker), the event sink, the eval environment and
-- any extra dispatch methods.
function M.rpc(deps, listener, opts)
    local rpc = assert(deps.rpc, "no rpc module")
    assert(deps.io, "no transport")
    assert(listener, "no rpc listener")
    -- The options table is handed over WHOLE rather than copied key by
    -- key. An explicit list bought nothing and silently dropped every
    -- option added later: eval_target and eval_forward were lost that way,
    -- so a worker-hosted server quietly reported itself as main-hosted and
    -- refused to forward. launcher.rpc reads the keys it knows about.
    return rpc.new(deps.io, listener, opts or {})
end

-- Construct the FTP server.
--
-- mounts is deliberately a caller-supplied value and defaults to nothing:
-- the launcher ships the mount ROUTER, never a save-mount backend. Account
-- mounts are injected at runtime by the research side when they are wanted.
function M.ftp(deps, fds, opts)
    local ftp = assert(deps.ftp, "no ftp_server module")
    opts = opts or {}
    return ftp.new(assert(deps.io, "no transport"),
                   assert(deps.fs, "no filesystem"),
                   assert(fds.ftp, "no ftp control listener"),
                   assert(fds.pasv, "no ftp passive listener"),
                   assert(opts.ip, "no advertised ip"),
                   opts.passive_port or M.PORTS.pasv,
                   opts.clock,
                   opts.on_event,
                   opts.mounts and {mounts = opts.mounts} or nil)
end

-- Close a server of either kind. ftp_server exposes close_all (it owns
-- several sessions), rpc exposes close.
function M.close_server(server, why)
    if not server then return end
    pcall(server.close_all or server.close, server, why or "server stopped")
end

return M
