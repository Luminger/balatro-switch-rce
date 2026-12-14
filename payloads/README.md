# Bundled payloads

Lua that is **pushed to a running launcher** over RPC and executed once.
Payloads are not part of the save archive: nothing here is installed on the
console, so a payload can be changed, run and forgotten without rebuilding
or re-restoring a save, and without costing savedata space or log lines.

```sh
loverce run <ip> --payload payloads/manifest.lua
loverce run <ip> --payload payloads/manifest.lua lines
```

A payload is one Lua file, or a **directory with a `main.lua`**:

```sh
loverce run <ip> --payload research/survey          # runs research/survey/main.lua
```

`main.lua` is what runs. Every other Lua file in the directory is loaded
into the launcher's state first, as a module under the directory's name, so
`main.lua` and its modules can `require` each other:

| file in `survey/`     | required as            |
| --------------------- | ---------------------- |
| `lib/util.lua`        | `survey.lib.util`      |
| `steps/init.lua`      | `survey.steps`         |
| `main.lua`            | not a module; it runs  |

Files that are not Lua are left behind. The modules stay loaded until the
title restarts; running the payload again replaces them. A directory without
a `main.lua` is not a payload and is refused; `loverce stage` loads a plain
module tree without running anything. A payload directory cannot be named
`launcher`.

Requiring a module that does not exist is an ordinary Lua error on every
supported title, so `pcall(require, "survey.optional")` is safe.

## The format

One file (or a directory's `main.lua`), returning one table:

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

**Logging is also how a payload reports progress.** Every line goes to the
screen and to whoever is following (`loverce logs <ip>`, or
`LauncherClient.follow_logs()` from a script), pushed as it is written. A
payload that runs for minutes is watched that way while the call that
started it is still waiting for its result. One that does its work in its
own `love.thread` logs from there with the same functions: those lines
reach a follower without passing through the main thread, so they keep
arriving while main is busy and remain readable if it wedges. No status
channel and no polling call are needed.

Raising is fine - the RPC layer returns the error and a traceback. Returning
`nil, "reason"` is for conditions the payload expects and can explain.

## Where payloads run

On the **main thread**, always: `loverce run --payload` pushes with eval target `main`.

The RPC server normally serves from a worker thread, and that worker's state
is deliberately not the launcher's - `launcher.fingerprint` is a stub there,
`launcher.log` hands its lines on rather than keeping them, and `love` is a
shim holding one borrowed C function. A payload evaluated in a worker would therefore answer
from something that merely looks like the launcher, so
`src/lua/launcher/payload.lua` refuses to run anywhere else instead of reporting
a half-truth.

The host wraps each file in `(function() ... end)()`, so nothing is quoted or
escaped and a syntax error is reported against the payload's own lines.

## Not payloads

- `build/screenshot.py` has the emulator save a screenshot of the real
  launcher's guest framebuffer (`capture`) and publishes a manually reviewed
  one as `docs/screenshot.png` (`promote --reviewed`). It is not a payload
  and not an off-target renderer.
