# Launcher: network recovery and auto-sleep

## Network rebind is not a title restart

The launcher does not terminate or relaunch its title from RPC. Its workers
may still own native resources when an operation has not returned, and a
transport timeout does not prove they have retired. An operator decides when
to close the title; an uncertain request is never replayed as a substitute.

A still-running launcher can rebind its own RPC/FTP listeners after IP
changes or sleep/wake. Rebinding listeners does not exit the title or release
unrelated service handles. Health is established by actual replies, not by
waiting a fixed number of seconds.

## Keep the screen awake: applet state, not frame rendering

The launcher uses `launcher/awake.lua` to request an auto-sleep-disabled applet
section and read back its state. In the exact Balatro 1.0.1o SDK image,
`BeginAutoSleepDisabledSection` at `sdk+0x1d6890` uses the
`ISelfController` vtable at `+0x138`; `IsAutoSleepDisabled` at
`sdk+0x1d6980` reads through `+0x140`. The direct wrapper checks the
service Result and readback; an unknown build is refused before native
calls. On hide/quit the launcher releases its bit, and on focus/wake it
restores it. Rendering frames alone is not an auto-sleep proof.

A reversible local probe measured starting state `0`, set(1) → Result 0 and
readback `1`, then set(0) → Result 0 and readback `0`, with RPC health
remaining `6*7=42`. An earlier manual relaunch also observed `awake=true`,
`held=true` and RPC `42`. The full inactivity interval was not observed;
bit readback does not prove the screen stays lit for that interval.

These are offline image and local-console observations, **not** a reason to
contact Nintendo servers or to relaunch the title programmatically.
