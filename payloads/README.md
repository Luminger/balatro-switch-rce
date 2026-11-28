# Bundled payloads

Lua that is **pushed to a running launcher** over RPC and executed once.
Payloads are not part of the save archive: nothing here is installed on the
console, so a payload can be changed, run and forgotten without rebuilding
or re-restoring a save, and without costing savedata space or log lines.

```sh
python3 rpc.py <ip> --payload payloads/manifest.lua
python3 rpc.py <ip> --payload payloads/manifest.lua lines
```

## The format

One file, returning one table:

```lua
return {
    payload = "manifest",                  -- identifier, matches the filename
    summary = "one line, for humans",
    run = function(ctx, args) ... end,     -- returns a value, or nil + reason
}
```

`run` gets:

| field         | what it is                                                      |
| ------------- | --------------------------------------------------------------- |
| `ctx.launcher`| the launcher table (`__LAUNCHER`): state, console, services     |
| `ctx.info`    | the resolved image: `sdk_base`, `off`, `profile`, `game`        |
| `ctx.ffi`     | the VM's ffi module                                             |
| `ctx.log`     | `launcher.log`: `info`, `warn`, `error`, `success` (facility, text) |
| `args`        | the CLI's positional arguments, as strings                      |

`ctx.info` is `nil` when the running binary was not recognised: the console
and RPC deliberately still serve in that state, so a payload that needs
native calls has to say so itself.

Log records include an explicit one-letter severity and a separate facility,
for example `ctx.log.info("APP", "ready")` → `I [APP] ready`. Facilities are
closed and `[OPERATOR]` is reserved for actionable messages.

Raising is fine - the RPC layer returns the error and a traceback. Returning
`nil, "reason"` is for conditions the payload expects and can explain.

## Where payloads run

On the **main thread**, always: `rpc.py` pushes with eval target `main`.

The RPC server normally serves from a worker thread, and that worker's state
is deliberately not the launcher's - `launcher.log` and
`launcher.fingerprint` are no-op stubs there and `love` is a shim holding one
borrowed C function. A payload evaluated in a worker would therefore answer
from something that merely looks like the launcher, so
`src/launcher/payload.lua` refuses to run anywhere else instead of reporting
a half-truth.

The host wraps each file in `(function() ... end)()`, so nothing is quoted or
escaped and a syntax error is reported against the payload's own lines.

## Not payloads

- `tools/screenshot.lua` never touches a console. It drives this launcher's
  own UI off-target under luajit with `love` stubbed out and rasterises the
  captured draw calls on the host, to regenerate `docs/screenshot.png`.
- `payloads/f0283/` is exploit research against `bsdsockets`, not a bundled
  payload: it is a chain under development with its own driver scripts, and
  it does not follow this format.
