# LÖVE 2D Switch RCE

Userland code execution on the Nintendo Switch 1 and 2, in LÖVE-engine
titles that mount their savedata ahead of romfs: a payload delivered
**entirely inside save data** that completely replaces the game with a
networked Lua REPL and an FTP server. No cartridge or romfs modification,
no title update, no CFW on the target console: the save is installed with
an ordinary save manager (or arrives through Nintendo's own official save
transfer) and the title boots straight into the launcher instead of the
game.

One launcher serves every supported title. The payload is identical in
every archive - same files, same fingerprint - and the running image is
identified ONCE at boot: `love.graphics.present` anchors the main module
and its memcpy GOT entry anchors the SDK, each checked against the profiles
in `src/lua/launcher/offsets.lua`. An unrecognized main/SDK pair is unsupported
and stops there. What differs per title is only what the console imposes:
the application id, the save sizes and the save-identity directory.

RPC and FTP each run in their own dedicated worker thread, always; there is
no main-thread server and no fallback. A worker that cannot start is a
reported network error that the launcher retries, not a silent downgrade.

![Launcher status screen after the network came up](docs/screenshot.png)


## What this is

- **A proof of concept, not a product.** It demonstrates that a Switch
  title's savedata can shadow its executable's own LÖVE entry points, and
  that a save alone is enough to run attacker-authored code inside the
  game's process.
- **Userland only.** Everything runs inside the title's own process: no
  kernel, no sysmodule, no backup loading, no piracy. It does not bypass
  Nintendo's DRM and cannot run commercial games.
- **A research and instrumentation tool.** What you get on a supported
  console is an on-screen status console, a Lua REPL reachable over TCP
  (`loverce`, port 9026) and an FTP server for the launcher's own files
  (ports 5000/5001), enough to inspect, script and re-stage the title
  from your PC without re-flashing a save.
- **Verified on hardware**: tested with the Balatro **physical cartridge
  for Switch 1** on both a Switch 1 and a Switch 2 (after Nintendo's
  official save transfer),
  at both the patch level the cartridge ships and the latest Balatro
  patch.
- **Written for exact images**: the Switch 1 edition at the cartridge's
  stock patch level (**1.0.1f**) and at the latest patch (**1.0.1o**);
  see `src/lua/launcher/offsets.lua`.

Using this software may violate Nintendo's terms of service and can get a
console banned. Run it on hardware you own and accept the risk yourself.

## Why this works

Balatro on the Switch is a [LÖVE](https://love2d.org/) game: the retail
executable is a LÖVE runtime that loads `conf.lua` and `main.lua` from
romfs. LÖVE's `love.filesystem` mounts the **savedata ahead of romfs**, so
identically-named files in savedata shadow their romfs counterparts. A
save that carries `.lovegame/conf.lua`, `.lovegame/main.lua` and
`.lovegame/launcher/*.lua` therefore replaces the game's own `main.lua`: the
title boots straight into a standalone launcher instead of Balatro. (The
save's `conf.lua` only runs the game's own, so the title starts with the
configuration its game wrote.) The
save is written with an ordinary save manager (JKSV) on a hacked console,
or on Switch 2 it simply arrives with the official transfer, which moves
the save verbatim.

## What you get

- A full-screen status console painted on the very first frame (build
  id, per-file hashes, boot/network events) before any fingerprinting or
  SDK initialization.
- **RPC**: evaluate Lua in the title's process,
  `loverce run <console-ip> 'return 2+2'`.
- **FTP**: read/replace the launcher's own files (`conf.lua`, `main.lua`,
  `launcher/*.lua`), so the launcher re-stages itself without a save restore.
- An append-only savedata log of every RPC/FTP peer, command and transfer
  (passwords are never logged), a phase breadcrumb that survives aborts,
  and socket rebind recovery after sleep/wake. Save logging is a switch
  (`log.set_file_logging(false)`) for heap-sensitive work; the console is
  unaffected.
- **Play the game instead**: **hold either stick down** while the title
  starts and the launcher hands the title to the game before anything of
  the launcher exists: the game runs from its own `main.lua`, in its own
  main loop. It is checked once, as the title starts: nothing waits and
  nothing is shown. A stick and not a button, because a title cannot see a
  button that was already down when it started - the system withholds it
  until it is released (measured on an OLED, down to the SDK's own
  `nn::hid::GetNpadState`), while a held stick is reported at once.
  Atmosphère's own hold-a-button overrides read the pads as a system
  module, which a title cannot. The chords are configurable in
  `src/lua/launcher/passthrough.lua` (`M.CHORDS`): any direction of either
  stick, alone or combined. Buttons are not offered. If the game cannot be
  started the launcher comes up as usual and its log says why.
- **Native calls with the full AArch64 ABI**: `love.ffi.declare` turns any
  address in the title's process into an ordinary Lua function, with up to
  eight integer/pointer and eight float/double arguments and a
  void/integer/pointer/float/double return. See *Calling native code* below.

## Calling native code

The retail LuaJIT cannot call a cdata function pointer: its `lj_vm_ffi_call`
was linked with no body, so `ffi.cast("int(*)(int)", addr)(1)` executes an
undefined instruction and kills the process. The marshalling around it is
intact, so the launcher rebuilds the dispatch from gadgets already in the
title's SDK and exposes it as plain Lua:

```lua
local sdk = package.loaded["launcher.app"].info.sdk_base
local pow = love.ffi.declare("double", {"double", "double"}, sdk + 0x544470)
return pow(2, 10)            --> 1024
```

Up to 8 integer/pointer and 8 float/double arguments and a
void/integer/pointer/float/double return; stack-passed arguments, struct
returns, varargs and `long double` are refused at declare time with a reason.
Three quirks of this build bite any Lua written against the title: `0ULL` is
not a 64-bit literal, 64-bit cdata `==` is false for equal values (use
`love.ffi.u64_eq`), and a Lua metamethod on a cdata kills the process (use
`love.ffi.metatype`). The full call surface is in
[`docs/LAUNCHER-API.md`](docs/LAUNCHER-API.md); the instruction-level evidence
for the quirks is in
[`docs/luajit-build-defects.md`](docs/luajit-build-defects.md).

## Supported titles

| Title / edition              | `--game`                 | Application ID / recovered images          | Hardware status                              |
| ---------------------------- | ------------------------ | ------------------------------------------ | -------------------------------------------- |
| Balatro                      | `balatro`                | `0100CD801CE5E000` (1.0.1f, 1.0.1o)        | Switch 1 and Switch 2 compatibility mode    |
| Gravity Circuit (Western)    | `gravity-circuit`        | `01008D9019128000` (v0, v655360)           | Switch 1 unified port (1.2.1 live)          |
| Gravity Circuit (Japan)      | `gravity-circuit-japan`  | `010030F01AF7E000` (1.0.8)                 | 1.0.8 cartridge on a Switch OLED            |
| Arco                         | `arco`                   | `0100E6601ACB6000` / `...6800` (v0, v1.1.0, v1.2.0*) | Switch 1 unified; Switch 2 on earlier port |

Titles are declared in [`build/games.py`](build/games.py) and images in
[`src/lua/launcher/offsets.lua`](src/lua/launcher/offsets.lua). Adding a title is
one entry in each: the application id, save sizes and save identity, plus a
profile naming that image's `present`/`got_memcpy` RVAs and SDK offsets.
There is no per-title Lua, no vendored tree and no fork.

The save sizes determine the archive's metadata; the identity is the
archive prefix. `build/build.py` refuses a game with no native image profile and
cross-checks the prefix and application ID against its profiles. At runtime
the **executable code signature**, not a save label, selects the image;
a save identity is not independent proof of which code is running.

### Ports and credits

Gravity Circuit and Arco were ported by **figurophobia**
([GravCirc-Switch-rce](https://github.com/figurophobia/GravCirc-Switch-rce),
[arco-switch-rce](https://github.com/figurophobia/arco-switch-rce)) and
contributed as separate launcher trees; their offset recovery is what made
those titles work. Those trees have since been folded into the shared
launcher, so the ports now run the same code as Balatro rather than a copy
of an earlier revision of it. Per-image notes are in
[`docs/ports/`](docs/ports/).

The renderer and launcher are shared, and so is how they start: from
`main.lua`, on every title. Each title starts with its own game's
`conf.lua` - the save's `conf.lua` does nothing but run it, and a title
that reads `conf.lua` before its save is mounted reads the game's directly.
Where that configuration asks for no window (Gravity Circuit's does), the
shared `main.lua` repairs the nil argument table and opens a native-size
window (`setMode(0, 0)`) before starting the same console renderer.

The ports rode an earlier revision of the native-call chain. They now get
the current one, including worker threads, shared-memory transport and the
metamethod guard their forks had dropped.

## Building

Enter the development shell and build a title's archive:

```sh
nix develop -c python3 build/build.py -o love2d-balatro.zip                            # default
nix develop -c python3 build/build.py --game gravity-circuit      -o love2d-gravcirc-eshop.zip
nix develop -c python3 build/build.py --game gravity-circuit-japan -o love2d-gravcirc-japan.zip
nix develop -c python3 build/build.py --game arco                 -o love2d-arco.zip
```

All four supported editions contain the **same payload**; they differ
only in JKSV metadata and, where required, the save-identity directory.
The two Gravity Circuit editions even share the identity, but have
**different application IDs and save sizes**. The reported build fingerprint
is identical across every archive.

Every build validates Lua syntax, runs the Lua and Python suites, and
cross-checks two things that are stated twice and must agree: the archive
fingerprint against `launcher/fingerprint.lua`, which is what the console
will compute from the files it actually has, and the save identity against
the image profiles that claim the title. A manifest is written next to the
archive so a pulled log's per-file hashes can be matched to the exact tree
that produced it.

Opt-in exact-image tests check the native-call gadget bytes at each title's
declared offsets (and, for Gravity Circuit, resolve every declared
NIFM/socket and save-mount RVA through the SDK symbol table). They skip
unless you point them at your own private flat dumps, each directory holding
`main.flat.bin`/`sdk.flat.bin` at file-offset == virtual-address:
`LAUNCHER_FLAT_DIR` (Balatro), `LAUNCHER_GC_FLAT_DIR` (Western Gravity
Circuit, a root with `base/` and `update/`), `LAUNCHER_GC_JAPAN_FLAT_DIR`
(the Japanese edition), and `LAUNCHER_ARCO_FLAT_DIR` (Arco). No dumps are
redistributed.

The opt-in, private-profile emulator integration runner is described in
[`docs/EMULATOR-TESTS.md`](docs/EMULATOR-TESTS.md); it boots the vanilla
title before testing the launcher. Both Balatro images, Arco v0 and v1.1.0,
and the Western v0 and Japanese 1.0.8 Gravity Circuit images passed
worker-hosted RPC/FTP, account-survey, stress and rebind checks in a patched
Ryujinx-derived emulator (`build/ryubing-closed-session.patch`). The
Japanese 1.0.8 cartridge has also run the shared launcher on a Switch OLED:
the native probes including raw-SVC threads, RPC, FTP, the pushed log and
the play-the-game stick. The Western 1.2.1 and Arco 1.2.0 updates were not
locally rerun (*Arco v1.2.0 remains the porter's image claim*). Emulator observations
are not hardware verification; no copyrighted title content, keys or firmware
are shipped.

The archive contains no game profiles or settings: only launcher files, the
bundled font license, and generated JKSV metadata with a **zero account
UID**; no personal data is embedded or consulted.

The screenshot above is the emulator's own screenshot of the **guest
framebuffer**, not a LuaJIT rasterization. Reproduce it with a private, provisioned profile, then
manually inspect the untracked capture before publishing; see
[`docs/EMULATOR-TESTS.md`](docs/EMULATOR-TESTS.md).

## Installing on a hacked Switch 1

Copy the built zip to the console's `JKSV/<title>/` folder on the SD card
(the exact folder name is printed at the end of the build, e.g.
`JKSV/Balatro/` or `JKSV/Gravity Circuit/`), then restore it from JKSV.
**The restore deletes that title's current save**: the launcher is a
standalone console, not a mod layered on top of gameplay. Launch the title;
the status screen comes up with the RPC/FTP addresses once the network is
ready.

## Getting the save onto a Switch 2

The Switch 2 runs the Switch 1 Balatro edition in backward-compatibility
mode, and Nintendo's own console-to-console transfer carries save data
across verbatim: the launcher files ride along inside the save. No CFW or
other modification is needed on the Switch 2 itself.

1. On the hacked **Switch 1**, restore the built launcher save with JKSV
   (this replaces the Balatro save there).
2. Transfer the save to the **Switch 2** using Nintendo's official path:
   either the full system transfer or the per-game **Save Data Transfer**
   from the Switch 2's system settings.
3. On the Switch 2, launch Balatro (the Switch 1 edition, the physical
   cartridge). The shadowed
   `conf.lua`/`main.lua` load from savedata, the fail-closed image checks
   pass in compatibility mode, and the launcher comes up. Verify the
   status row and `loverce run <console-ip> 'return 2+2'`.

A separately released **native Switch 2 Balatro** binary is a different
image and cannot inherit these Switch 1 gadget offsets; the resolver fails
closed on it.

## Live use

The status bar shows the address of each service, for example
`RPC 192.168.1.50:9026    FTP 192.168.1.50:5000`. The RPC and FTP
services are unauthenticated and unencrypted, by choice.

`loverce` is the command-line client, one binary for Windows, Linux and
macOS. Build it with `cargo build --release` in `src/rust/` (the `rust` dev
shell has the toolchain: `nix develop .#rust`).

```sh
loverce status  <console-ip>                          # build, image, state
loverce logs    <console-ip>                          # the log, as it is written
loverce run     <console-ip> 'return 2+2'             # a Lua chunk
loverce run     <console-ip> --payload payloads/mounts.lua
loverce stage   <console-ip> my/modules --on worker   # until the title restarts
loverce slots   <console-ip>                          # accounts, and which is running
loverce install <console-ip> love2d-balatro.zip --slot "Second user"
curl --disable-epsv ftp://<console-ip>:5000/launcher_log.txt
```

`run` evaluates in the RPC worker unless told `--on main`; a payload always
runs in the launcher's own state. `stage` loads Lua modules into a running
state and writes nothing to the save. `logs` prints what the launcher has
logged and then every line as it is written, from any thread, pushed by the
console rather than polled; it keeps working while the main thread is busy.

## Updating

`loverce install` writes a newly built archive into **another account's**
save for the same title. The account the launcher is running as is never
written: it is the way back in if the new build does not boot. Launch the
title as the other account to run the new build. Nothing is deleted from the
target save, and every file is read back and compared after writing.

`loverce slots` lists the accounts and names for `--slot`.

Both work against every release. `loverce` brings the console side with it
and loads it into the running launcher, so that launcher needs nothing of
its own; and for these two commands and `status` it also speaks the earlier
protocol of releases v1.0.0 and v1.1.0. Everything else assumes the current
protocol, so such a launcher is updated first. This has run on hardware (OLED, Balatro
1.0.1o): from the published v1.0.0 and v1.1.0 archives and from two later
builds, into an empty save and into saves holding an older build, with what
landed compared against the archive independently of the launcher.

A console with only one account is updated the way the launcher was first
installed, by restoring the archive with a save manager.

The title is closed from the HOME menu. `love.event.quit()` has always
crashed it on hardware, so the launcher removes it.

If Wi-Fi is not ready, the screen stays responsive and network setup
continues when an address arrives; a long update gap or repeated listener
errors trigger a socket rebind after sleep/wake (that path has offline
tests but still needs a real suspend/resume check). Startup failures show an `E` severity with their reason, not a false
listening claim.

A broken savedata shadow can be recovered with a known-good JKSV restore
or an external save manager; there is no in-app kill switch.

## Documentation

- [`docs/LAUNCHER-API.md`](docs/LAUNCHER-API.md) - the API a payload or an
  RPC `eval` can call (logging, the native-call surface, the payload `ctx`);
  generated from source.
- [`docs/rpc-protocol.md`](docs/rpc-protocol.md) - the RPC wire format,
  methods, error codes and client library.
- [`docs/EMULATOR-TESTS.md`](docs/EMULATOR-TESTS.md) - the opt-in emulator
  integration harness and what each profile proves.
- [`docs/ports/`](docs/ports/) - per-image port notes for Gravity Circuit
  and Arco.
- [`docs/SWITCH2.md`](docs/SWITCH2.md) - the Switch 2 compatibility-mode
  portability boundary.
- [`docs/RESTART-AND-AWAKE.md`](docs/RESTART-AND-AWAKE.md) and
  [`docs/ROAMING.md`](docs/ROAMING.md) - suspend/wake and Wi-Fi roaming
  recovery.
- [`docs/luajit-build-defects.md`](docs/luajit-build-defects.md),
  [`docs/vm-defects-observed.md`](docs/vm-defects-observed.md),
  [`docs/NATIVE-CALL-STATE.md`](docs/NATIVE-CALL-STATE.md),
  [`docs/native-entry-without-gclist.md`](docs/native-entry-without-gclist.md)
  and [`docs/thread-lifetime-faults.md`](docs/thread-lifetime-faults.md) -
  the LuaJIT/native-call internals and research notes.
- [`AGENTS.md`](AGENTS.md) - contributor/agent orientation and the gates.

## Legal

Code: **GPL-3.0** (see `LICENSE`). The bundled JetBrains Mono subset in
`src/lua/launcher/assets/` is under the SIL Open Font License 1.1 (`OFL.txt`), which
also ships inside every built save archive.

"Balatro", "Gravity Circuit", "Arco" and "Nintendo Switch" are trademarks
of their respective owners; this project is not affiliated with or endorsed
by any of them, nor by the games' developers or publishers. It ships no
copyrighted game code, assets, keys or firmware: you supply your own legally
obtained titles. This is a proof of concept for consoles you own. The
authors take no responsibility for what you do with it.
