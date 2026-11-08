# Balatro launcher: restarting and Horizon auto-sleep

## Restart: do not use `rpc.py --restart` / `--reset`

`rpc.py` previously sent `love.event.quit("restart")` from inside the active
RPC request and printed `restarting`. On this Switch build the operator
observed that this **crashes/exits the title instead of bringing it back**.
Both CLI flags now fail *locally* with status 2, without contacting the
console. The old output was a queued-event acknowledgment, not evidence of a
completed restart.

There are two distinct restart mechanisms:

1. **LÖVE's Lua-state restart:** upstream LÖVE 11.4's `callbacks.lua`
   `love.run` processes the quit event, returns `"restart"`; `boot.lua`
   propagates it; `src/love.cpp` closes the Lua state and loops to create
   another. Sources: [callbacks.lua](https://github.com/love2d/love/blob/11.4/src/modules/love/callbacks.lua),
   [boot.lua](https://github.com/love2d/love/blob/11.4/src/modules/love/boot.lua),
   [love.cpp](https://github.com/love2d/love/blob/11.4/src/love.cpp).
   Our savedata `main.lua` **does not define `love.run`**, so the embedded
   default is expected to handle quit. But upstream source does *not* prove
   that the commercial Nintendo port can safely tear down and reinitialise
   its graphics, thread, applet, BSD socket and our native fiber-call state.
   No Switch-port teardown trace has been captured; the exact crash reason
   is **unknown**. Do not retry this as an automated experiment.
2. **Horizon application relaunch:** the exact Balatro 1.0.1o SDK image
   (`work/balatro/exefs/sdk`, SHA-256 `52523b917913f595773b5bccb6517769d5017d8434bb7b397abe1732e525c09d`)
   has two different APIs. `nn::oe::RestartProgram()` at **sdk+0x3c76c0**
   uses cmd121 followed by **cmd120** (kind 2). `nn::oe::RequestToRelaunchApplication()`
   at **sdk+0x3c4f90** uses **cmd12**, ApplicationId **0**, and returns.
   [Switchbrew](https://switchbrew.org/wiki/Applet_Manager_services) and
   [libnx](https://switchbrew.github.io/libnx/applet_8h.html) document zero
   as the current application. Ghidra and live vtable reads establish the
   exact Balatro SDK method addresses; `bl/relaunch.lua` calls the *raw*
   cmd12 method, checks the Result, and preserves durable before/after
   markers. `bl/app.lua` waits until the RPC reply has been sent and closed,
   then requests cmd12 and posts a **normal** `love.event.quit()`.

**Measured on Switch 2:** cmd120 displayed “software was closed because an
error occurred” in **two** trials. The second trace ends at `restart-before`
with cmd121 Result 0 and no return from cmd120. It is retired; its precise
failure mechanism remains unknown. The **cmd12** path returned Result 0 on
two independent processes, exited normally, and requested a **user-selection
prompt**. In the repeat, after the operator selected a user, a new process
booted ~6.5 seconds after the request with different ASLR bases, RPC `42`,
and auto-sleep readback true. In the first trial user selection was delayed
for several minutes; the new boot was therefore delayed as well. This is a
**working interactive title restart**, not an unattended one. Evidence:
`work/balatro-payload/evidence/title-os-relaunch-cmd12-20261107T122705Z/`
and `title-os-relaunch-cmd12-repeat-20261107T123509Z/`.

The host command requires two explicit acknowledgments:
`rpc.py <console-ip> --os-relaunch --allow-title-exit --allow-user-prompt`.
It only reports that the request was queued; the user must select an account
on the console. `rpc.py --restart` and `--reset` remain disabled. A hung
RPC server cannot be restarted by the host.

**Prompt limitation:** Balatro's published `control.nacp` contains
`StartupUserAccount=1` (**Required**) at `0x3025`,
`UserAccountSwitchLock=0` at `0x3026`, and
`StartupUserAccountOption=0` at `0x3141`.
[Switchbrew's NACP table](https://switchbrew.org/wiki/NACP_Format)
identifies these fields. The cmd10 storage alternative feeds the *UserChannel*
launch parameter (kind 1), not *AccountPreselectedUser* (kind 2), so putting
a UID in that storage is not a demonstrated way to skip qlaunch's prompt.
No supported unprivileged prompt-free relaunch path has been established.


## Keep the screen awake: applet state, not frame rendering

The old launcher only detected focus/sleep *after it happened* and reopened
sockets on resume (`bl/app.lua`). It had **no auto-sleep prevention call**.
Rendering frames does not report HID activity, and LÖVE's
`love.window.setDisplaySleepEnabled(false)` governs the SDL/display
screensaver (already false by default), not necessarily Horizon's separate
applet inactivity setting.

In the exact 1.0.1o SDK image, `BeginAutoSleepDisabledSection` at
`sdk+0x1d6890` uses `ISelfController` vtable **+0x138** to set the bit;
`IsAutoSleepDisabled` at `sdk+0x1d6980` reads through **+0x140**. Those
Nintendo SDK wrappers call `AbortImpl` on a nonzero service Result, so
`bl/awake.lua` uses the same *instruction-confirmed* vtable methods directly
and checks both the returned Result and readback. The getter stub
`sdk+0x5eefb0` has an exact 8-byte code-image gate. Unknown builds are
refused before native calls; the launcher continues if a service call fails.

**Live reversible probe (Switch 2, compatibility-mode title):** starting
state `0`; set(1) → Result 0, query → `1`; set(0) → Result 0, query → `0`;
independent `6*7` RPC health → `42`. Subsequently, the new `bl/awake.lua`
module was hot-loaded and its own `query/enable/query/disable/query` returned
`false/true/true/true/false`; health remained `42`. This proves the native
setter, readback and module logic, **not** that the screen stayed on for the
full inactivity timeout.

After a manual relaunch the auto-sleep path was observed live: launcher
fingerprint `9b69693f`, `state=serving`, `awake=true`, `held=true`, RPC
`6*7=42`, and `[SYS] applet auto-sleep disabled (read back)` in the saved log.
On hide/quit the launcher releases its own bit, and it restores on focus/wake.
The full configured idle period has **not** been observed; bit readback alone
is not proof that the screen remains lit.

The original cmd120 candidate ran under fingerprint `55fb8080`; the working
cmd12 candidate ran under `903b8215` (21 Lua files), with **302 offline
checks**. The two live cmd12 traces and operator observation—not those
unit tests—establish the interactive title relaunch.
