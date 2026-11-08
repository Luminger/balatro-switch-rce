# Local archive retention (2026-11-02)

Removed superseded Balatro ZIPs and orphaned build manifests under
`work/balatro-payload/`. **Did not touch console/SD JKSV backups.** The five
local ZIPs retained are:

| Path under `work/balatro-payload/` | Why retain |
|---|---|
| `pulled/bl_auto.zip` | Pristine pre-launcher save for recovery. |
| `pulled/bl_runC.zip` | Process-abort evidence for the pre-laundered pointer call. |
| `pulled/bl_runD.zip` | First hardware-confirmed laundered one-pointer calls. |
| `pulled/BL-context-smoke-171321.zip` | Latest hardware backup: context SAVE match and one-shot replay guard. |
| `BL-context-clean-20261102T155856-60dbc0.zip` | Last validated local restore archive, fingerprint `a3de10ec`; corresponding manifest retained. |

Console JKSV Balatro folder was also pruned: **29 obsolete ZIPs removed**;
kept the original AUTO backup, boot #2 evidence backup, and known-good
`BL-a3de10ec-…zip` restore. Other titles were untouched. The new one-shot
thread-capability archive `BL-1db45c2b-20261102T163007963487-dcaa17.zip`
was then pushed and is a fourth console ZIP; its local source archive is
`work/balatro-payload/BL-thread-oracle-20261102T163007-f83b2c.zip`.
Its first run crashed **before any worker VM-dispatched call**: worker file
logging triggered `nn::fs::CommitSaveData` abort. Crash evidence is retained
as `pulled/BL-thread-crash-174413.zip` and
`evidence/thread-174357/01793637837_0100cd801ce5e000.log`.

The corrected, still one-shot build
`BL-2ea597e3-20261102T163747315550-71d5a2.zip` was pushed separately;
local archive `BL-thread-channel-20261102T163747-4ce9b4.zip`. It passes
configuration via a channel, never writes savedata from the worker, and
requires main to persist breadcrumbs before authorizing each worker native
step. The 17:51:07 hardware backup
`pulled/BL-thread-channel-success-175107.zip` and
`evidence/thread-175107/summary.md` record a successful VM-dispatched
worker RNG call and should be retained. New one-shot **fiber scalar/memcpy**
archive `BL-8c168c9a-20261102T172343120006-23a975.zip` was pushed; its
local source ZIP is `BL-fiber-scalar-20261102T172342-9feecc.zip`. It has
been restored: `pulled/BL-fiber-hardware-183940.zip` and
`evidence/fiber-183940/summary.md` retain the scalar PASS / memcpy MISMATCH.
The diagnostic follow-up `BL-6adc8dbf-20261102T173226408616-244a2b.zip`
(local `BL-fiber-diagnostic-20261102T173226-91def8.zip`) now records distinct
argument/output/canary/return rungs; hardware backup
`pulled/BL-fiber-diagnostic-184804.zip` and `evidence/fiber-184804/summary.md`
confirmed three GP arguments and captured return (the only failing Boolean
was LuaJIT cdata `==` on identical pointer values). The first real `--serve`
archive `BL-fc1c9d2d-20261102T180122386013-25a00f.zip` was pushed;
local `BL-first-serve-20261102T180122-3d72df.zip`. It started both servers
on 192.168.131.151. Host RPC, FTP log download and byte-exact Lua upload /
download / RPC require all succeeded without another restore; see
`evidence/serve-fc1c9d2d-live/summary.md`. The user kept the title running,
so there is no JKSV backup for this run—live TCP and FTP evidence is retained.
All new builds use unique ZIP names; retain recovery/evidence copies.
