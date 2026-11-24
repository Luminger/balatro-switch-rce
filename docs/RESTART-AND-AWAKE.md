# Balatro launcher: wait for health; do not force a title exit

## No remote restart/relaunch mechanism

**Do not use a host command to terminate, restart or relaunch Balatro.**
The operator observed that the so-called restart killed the title and did
not reliably bring it back. A title exit can drive additional fsp-srv
activity while a corrupted cache entry is still live. The OS cmd12 wrapper,
`BL:scheduleRelaunch()`, its reply-ack worker channel and both CLI
`--os-relaunch` paths have therefore been **deleted**, not hidden behind
flags. LÖVE's `love.event.quit('restart')` path is also unsupported.

Earlier local traces recorded two cmd12 calls returning Result 0 and, after
manual user selection, a new title process. Those historical observations
do **not** establish a safe or reliable restart for this exploit's current
heap state. They are not a reason to call cmd12 again. A transport-uncertain
request must never be replayed or treated as permission to kill the title.

When the operator has independently hard-restarted the console and launched
Balatro, the host should **wait for health**: local JSON-RPC connectivity,
then three consecutive small main-thread eval replies from the expected
title/build, and a read-only ownership check. If the RPC is absent or the
main thread is busy, continue waiting on the local endpoint; do not send a
quit/relaunch request. The FS exploit host has a bounded, read-only helper
for that preflight. It does not contact Nintendo servers.

This is distinct from *network rebind* inside a still-running launcher:
on an IP change or sleep/wake, `launcher.app` can stop/reopen its own RPC/FTP
listeners without exiting the title. That path remains.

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
