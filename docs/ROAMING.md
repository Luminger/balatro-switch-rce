# Launcher: Wi-Fi AP roaming

## Why it previously stayed unreachable

`launcher/app.lua` only re-bound the three listeners on LÖVE focus/visibility
changes, an update-clock gap of >8 seconds, or three consecutive listener
`accept` errors. A normal Wi-Fi AP roam can produce **none** of those:
frames keep running, focus stays true, the listener's nonblocking `poll`
returns ordinary idle, and NIFM's IP was only queried at startup. A changed
DHCP address therefore left the screen advertising the **old** IP and the
FTP PASV handler handing clients the old address.

Two other independent liveness bugs made a same-address roam sticky: at the
time `launcher/rpc.lua` served a single client, and a half-open old TCP
connection could remain in `reading` / `would_block` forever, rejecting every
subsequent RPC client. (RPC now serves multiple clients concurrently, but the
stalled-client expiry below is still what frees a wedged socket.) `launcher/ftp_server.lua` allowed up to four idle control sessions without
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
* The focus/wake and worker-failure recovery remains intact. An AP
  roam that keeps the same DHCP address but is brief enough to escape the
  2-second poll cannot be observed as an IP change; stale-client deadlines
  handle that case. Neither mechanism claims to prevent Wi-Fi roaming or
  guarantee immediate reconnection during a network outage.

## Tests and rollout

Deterministic offline tests simulate IP A → IP B → no IP → IP C without a
title relaunch and verify that listeners close/rebind and that status uses
the new IP. They also expire a half-open RPC client, an idle FTP control
session, and close every FTP control session on rebind. These run as part of
the launcher suite (`nix develop -c luajit test/run.lua`).

RPC and FTP are served from dedicated worker VMs (`rpc_host`/`ftp_host`
spawn the `rpc_worker`/`ftp_worker` programs); `app.lua` binds no listeners
itself, and a rebind stops the workers and waits for the ports to release
before fresh ones are created. The half-open-RPC-client recovery path has
been validated on hardware (a deliberately idle RPC connection is closed
after the idle timeout and a fresh request then succeeds), without changing
APs. **An actual AP-roam test remains open**: no hardware evidence yet for
NIFM address-change detection or FTP behaviour during a roam.
