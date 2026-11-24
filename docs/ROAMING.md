# Balatro launcher: Wi-Fi AP roaming

## Why it previously stayed unreachable

`launcher/app.lua` only re-bound the three listeners on LÖVE focus/visibility
changes, an update-clock gap of >8 seconds, or three consecutive listener
`accept` errors. A normal Wi-Fi AP roam can produce **none** of those:
frames keep running, focus stays true, the listener's nonblocking `poll`
returns ordinary idle, and NIFM's IP was only queried at startup. A changed
DHCP address therefore left the screen advertising the **old** IP and the
FTP PASV handler handing clients the old address.

Two other independent liveness bugs made a same-address roam sticky:
`launcher/rpc.lua` has exactly one client, and a half-open old TCP connection could
remain in `reading` / `would_block` forever, rejecting every subsequent RPC
client. `launcher/ftp_server.lua` allowed up to four idle control sessions without
a timeout and, on reconnect, the launcher closed only *one* of the four;
the rest retained old sockets. PASV's 15-second timer only covered waiting
for a data socket, not a connected socket that stopped moving data.

## Recovery implemented

* Once every **2 seconds** of active service, read NIFM's current primary IP.
  If it changes or disappears, close all old RPC/FTP sessions and listeners,
  enter `connecting`, and retry until NIFM reports an address; create fresh
  listeners and advertise the new IP. No per-frame SDK call.
* Expire a stalled RPC client after **20 seconds without I/O progress**. A
  subsequent client can then be accepted even if the old TCP socket never
  raises HUP. This cannot interrupt an actively sending/receiving request;
  progress refreshes the deadline.
* Expire FTP idle control sessions after **90 seconds** and stalled transfers
  after **30 seconds**. Count activity on both control and data sockets.
  During a full listener rebind, call `close_all`, not `close` on just the
  active FTP client.
* The old focus/wake/repeated-listener-error recovery remains intact. An AP
  roam that keeps the same DHCP address but is brief enough to escape the
  2-second poll cannot be observed as an IP change; stale-client deadlines
  handle that case. Neither mechanism claims to prevent Wi-Fi roaming or
  guarantee immediate reconnection during a network outage.

## Tests and rollout

Deterministic offline tests now simulate IP A → IP B → no IP → IP C without
a title relaunch and verify that listeners close/rebind and that status uses
the new IP. They also expire a half-open RPC client, an idle FTP control
session, and close every FTP control session on rebind. All **291 launcher
checks pass** (run via `nix shell nixpkgs#luajit --command luajit test/run.lua`).

Changes were staged via FTP and read back on the console, fingerprint
**`9b69693f`** (20 Lua files). The **running** process still uses cached
`launcher.app`, `launcher.rpc` and `launcher.ftp_server`; this was a historical deployment
requiring an operator-managed fresh title process. **Do not invoke a host
title relaunch**: that mechanism has been removed because it can kill the
title without a healthy return. After the operator has safely hard-restarted
and Balatro is healthy, capture the screen's IP and `launcher_log.txt` while moving between
APs. Expect `[NET] rebinding after IP changed …` for a DHCP change, or an
`idle timeout` disconnect followed by a fresh accept for an unchanged IP.
After a manual relaunch, the console reported fingerprint `9b69693f`,
`state=serving`, NIFM IP `192.168.131.152`, RPC idle timeout 20 seconds,
FTP `close_all` installed, applet auto-sleep readback true, and `6*7=42`.
A deliberately idle RPC TCP connection was then **closed by the launcher after
20.09 seconds** (host observed EOF; log says `disconnect … idle timeout` at
20.016 seconds after connect). A fresh RPC request returned `42`. This
validates the half-open-client recovery path on hardware without changing
APs. **An actual AP-roam test remains open**: no hardware evidence yet for
NIFM address-change detection or FTP behaviour during a roam.
