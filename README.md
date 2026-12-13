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
in `src/launcher/offsets.lua`. An unrecognized main/SDK pair is unsupported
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
  (`rpc.py`, port 9026) and an FTP server for the launcher's own files
  (ports 5000/5001), enough to inspect, script and re-stage the title
  from your PC without re-flashing a save.
- **Verified on hardware**: tested with the Balatro **physical cartridge
  for Switch 1** on both a Switch 1 and a Switch 2 (after Nintendo's
  official save transfer),
  at both the patch level the cartridge ships and the latest Balatro
  patch.
- **Written for exact images**: the Switch 1 edition at the cartridge's
  stock patch level (**1.0.1f**) and at the latest patch (**1.0.1o**);
  see `src/launcher/offsets.lua`.

Using this software may violate Nintendo's terms of service and can get a
console banned. Run it on hardware you own and accept the risk yourself.

## Why this works

Balatro on the Switch is a [LÖVE](https://love2d.org/) game: the retail
executable is a LÖVE runtime that loads `conf.lua` and `main.lua` from
romfs. LÖVE's `love.filesystem` mounts the **savedata ahead of romfs**, so
identically-named files in savedata shadow their romfs counterparts. A
save that carries `.lovegame/conf.lua`, `.lovegame/main.lua` and
`.lovegame/launcher/*.lua` therefore replaces the game's own entry points: the
title boots straight into a standalone launcher instead of Balatro. The
save is written with an ordinary save manager (JKSV) on a hacked console,
or on Switch 2 it simply arrives with the official transfer, which moves
the save verbatim.

## What you get

- A full-screen status console painted on the very first frame (build
  id, per-file hashes, boot/network events) before any fingerprinting or
  SDK initialization.
- **RPC**: evaluate Lua in the title's process,
  `python3 rpc.py <console-ip> 'return 2+2'`.
- **FTP**: read/replace the launcher's own files (`conf.lua`, `main.lua`,
  `launcher/*.lua`, `workers/*.lua`), so the launcher re-stages itself without a
  save restore.
- An append-only savedata log of every RPC/FTP peer, command and transfer
  (passwords are never logged), a phase breadcrumb that survives aborts,
  and socket rebind recovery after sleep/wake. Save logging is a switch
  (`log.set_file_logging(false)`) for heap-sensitive work; the console is
  unaffected.
- **Play the game instead**: hold **ZL or ZR** while the title starts and
  the launcher steps aside and runs the game normally. The chord is
  configurable in `src/launcher/passthrough.lua` (`M.CHORDS`) - single
  buttons or combinations such as ZL+ZR. If the game cannot be started the
  launcher just comes up as usual.
- **Native calls with the full AArch64 ABI**: `love.ffi.declare` turns any
  address in the title's process into an ordinary Lua function, with up to
  eight integer/pointer and eight float/double arguments and a
  void/integer/pointer/float/double return. See *Calling native code* below.

## Calling native code

The retail build's LuaJIT cannot call a cdata function pointer at all: its
`lj_vm_ffi_call` was linked with no body onto eight bytes of alignment
padding, so `ffi.cast("int(*)(int)", addr)(1)` executes an undefined
instruction and kills the process. The marshalling around it is intact and
correct — only the dispatch is missing — so the launcher rebuilds that
dispatch out of gadgets already present in the title's SDK and exposes it as
plain Lua functions:

```lua
-- in an RPC chunk: resolve from the SDK's export table, then declare
local sdk  = package.loaded["launcher.app"].info.sdk_base
local pow  = love.ffi.declare("double", {"double", "double"}, sdk + 0x544470)
local blen = love.ffi.declare("size_t", {"const char *"},     sdk + 0x53b620)

return pow(2, 10)            --> 1024
```

Supported: up to 8 integer/pointer arguments (`x0`–`x7`), up to 8
float/double arguments (`d0`–`d7`), and a `void`/integer/pointer/`float`/
`double` return. Stack-passed arguments are **refused** at declare time
rather than mis-marshalled: both available return-capture gadgets pop their
saved registers from exactly where AAPCS64 puts the first stack argument, and
a census of the shipped images found no gadget without that collision.
Struct-by-value, hidden-`x8` struct returns, varargs and `long double` are
refused for the same reason — explicitly, with an error naming the cause.

Three further quirks of this LuaJIT build will bite you if you write Lua
against the title, and all four have one root cause (the VM was generated
with DynASM's FFI conditional off while the C library has `LJ_HASFFI=1`):

- `0ULL` is **not** a 64-bit literal — it evaluates to a plain number equal
  to that literal's constant-table index. Build constants with `ffi.cast`.
- 64-bit cdata `==` is **false for equal values**. Use `love.ffi.u64_eq` and
  `love.ffi.u64_is_zero`.
- Any **Lua metamethod on a cdata** kills the process. Use
  `love.ffi.metatype`, which refuses every fatal shape with a Lua error and
  allows the one that works (a table `__index`, methods included).

`docs/luajit-build-defects.md` has the instruction-level evidence for each,
including the dispatch-table artifact that proves the root cause.

`love.ffi.invoke(addr, ...)` is the same call with the older
integer-argument-only shape and a raw `x0` result. There is exactly **one**
native-call implementation behind both. `resolve.lua` selects a profile once
from main and SDK identity anchors; an unfamiliar image is refused before a
native call. `preflight` checks that the selected profile declares every
required RVA, not individual gadget bytes. Offline exact-image tests replay
the chain through pinned private SDK code. New code should use `declare`.

> Upgrading from the initial release: `launcher/fiber_call.lua` no longer exists.
> `love.ffi.invoke` is unchanged, so scripts that used it keep working; code
> that required that module directly should require `launcher.native_call` and call
> `gp_invoke` instead.

## Supported titles

| Title / edition              | `--game`                 | Application ID / recovered images          | Hardware status                              |
| ---------------------------- | ------------------------ | ------------------------------------------ | -------------------------------------------- |
| Balatro                      | `balatro`                | `0100CD801CE5E000` (1.0.1f, 1.0.1o)        | Switch 1 and Switch 2 compatibility mode    |
| Gravity Circuit (Western)    | `gravity-circuit`        | `01008D9019128000` (v0, v655360)           | Switch 1 unified port (1.2.1 live)          |
| Gravity Circuit (Japan)      | `gravity-circuit-japan`  | `010030F01AF7E000` (1.0.8)                 | 1.0.8 cartridge owned; emulator-tested      |
| Arco                         | `arco`                   | `0100E6601ACB6000` / `...6800` (v0, v1.1.0, v1.2.0*) | Switch 1 unified; Switch 2 on earlier port |

Titles are declared in [`games.py`](games.py) and images in
[`src/launcher/offsets.lua`](src/launcher/offsets.lua). Adding a title is
one entry in each: the application id, save sizes and save identity, plus a
profile naming that image's `present`/`got_memcpy` RVAs and SDK offsets.
There is no per-title Lua, no vendored tree and no fork.

The save sizes determine the archive's metadata; the identity is the
archive prefix. `build.py` refuses a game with no native image profile and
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

The renderer and launcher are shared, while window startup remains title
specific. Balatro uses the shared `conf.lua` to request native resolution;
Arco ships it too, but its shadowing still needs an independent check.
Gravity Circuit loads its romfs `conf.lua` before savedata is
mounted; that config disables the window and cannot be shadowed. Its shared
`main.lua` therefore repairs the nil argument table and opens the known-good
native-size window (`setMode(0, 0)`) before starting the same console renderer.

The ports rode an earlier revision of the native-call chain. They now get
the current one, including worker threads, shared-memory transport and the
metamethod guard their forks had dropped.

## Building

Enter the development shell and build a title's archive:

```sh
nix develop -c python3 build.py -o love2d-balatro.zip                            # default
nix develop -c python3 build.py --game gravity-circuit      -o love2d-gravcirc-eshop.zip
nix develop -c python3 build.py --game gravity-circuit-japan -o love2d-gravcirc-japan.zip
nix develop -c python3 build.py --game arco                 -o love2d-arco.zip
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

The exact-image gate recognizes the checked Balatro, Arco, and Gravity Circuit
flat NSO dumps by their SHA256 hashes. It checks the native-call gadget bytes
at each title's declared offsets and decodes the context-restore loads.
Gravity Circuit's gate also resolves every declared NIFM/socket function RVA
through the SDK dynamic symbol table, confirms the main `memcpy` GOT import,
checks its worker timer/sleep exports, resolves the save-mount wrappers to
their `MountTable` GOT entries, and checks each main-image signature,
including the Japanese edition's disambiguating `present` tail.
Balatro's gate checks its missing
`lj_vm_ffi_call` stub; Arco uses a different path, so that Balatro-specific
assertion is skipped for Arco. The image tests skip unless you point them at
your own dumps:
`LAUNCHER_FLAT_DIR=/path/to/dumps` containing `main.flat.bin` and
`sdk.flat.bin` (file offset == virtual address). No dumps are redistributed
here. Gravity Circuit uses a separate root containing `base/` and `update/`,
each with `main.flat.bin` and `sdk.flat.bin`; point `LAUNCHER_GC_FLAT_DIR` at
that root. The Japanese edition is a distinct application; its tested
1.0.8 image came from a physical cartridge, but the title ID also appears
in the Japanese download listing. `LAUNCHER_GC_JAPAN_FLAT_DIR` supplies its
private flat `main`/SDK pair (and optionally its control metadata). Its SDK
matches the Western image; its main NSO does not. No dumps are shipped.

An opt-in, private-profile emulator integration runner is described in
[`docs/EMULATOR-TESTS.md`](docs/EMULATOR-TESTS.md). It requires a vanilla
title boot before testing the launcher. Both supported Balatro images passed
its RPC/FTP checks in a Ryujinx-derived emulator; Arco v0 and v1.1.0
also passed worker-hosted RPC/FTP, the account survey and rebind tests with
the session-cleanup patch in `tools/ryubing-closed-session.patch`.
Gravity Circuit's Western v0 code image and the Japanese 1.0.8 image
recovered from a cartridge also passed worker-hosted RPC/FTP, account
survey, stress and rebind tests. The cartridge itself was transferred into
ignored local storage; a shared-launcher **hardware** check on it remains
outstanding. The Western 1.2.1
and Arco 1.2.0 updates were not locally rerun. *Arco v1.2.0 remains the
porter's image claim.* Emulator observations are not hardware verification;
no copyrighted title content, keys or firmware are shipped.

The archive contains no game profiles or settings: only launcher files, the
bundled font license, and generated JKSV metadata with a **zero account
UID**; no personal data is embedded or consulted.

The screenshot above is a cropped **emulator framebuffer**, not a LuaJIT
rasterization. Reproduce it with a private, provisioned profile, then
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
   status row and `python3 rpc.py <console-ip> 'return 2+2'`.

A separately released **native Switch 2 Balatro** binary is a different
image and cannot inherit these Switch 1 gadget offsets; the resolver fails
closed on it.

## RPC protocol

The RPC server speaks JSON-RPC 2.0 with a `JSONRPC/1` connection opener:
see `docs/rpc-protocol.md` for the wire format, methods, error codes and
the client library (`launcher_rpc.py` / `rpc.py`).

## Live use

The status bar shows the address of each service, for example
`RPC 192.168.1.50:9026    FTP 192.168.1.50:5000`. The RPC and FTP
services are unauthenticated and unencrypted, by choice.

```sh
python3 rpc.py <console-ip> 'return 2+2'
curl --disable-epsv ftp://<console-ip>:5000/launcher_log.txt
curl --disable-epsv -T local.lua ftp://<console-ip>:5000/launcher/local.lua
```

Use RPC to inspect a newly uploaded Lua file immediately, or relaunch the
title to load replacements for already-required modules.

If Wi-Fi is not ready, the screen stays responsive and network setup
continues when an address arrives; a long update gap or repeated listener
errors trigger a socket rebind after sleep/wake (that path has offline
tests but still needs a real suspend/resume check). Startup failures show an `E` severity with their reason, not a false
listening claim.

A broken savedata shadow can be recovered with a known-good JKSV restore
or an external save manager; there is no in-app kill switch.

## Legal

Code: **GPL-3.0** (see `LICENSE`). The bundled JetBrains Mono subset in
`src/launcher/assets/` is under the SIL Open Font License 1.1 (`OFL.txt`), which
also ships inside every built save archive.

"Balatro" and "Nintendo Switch" are trademarks of their respective owners;
this project is not affiliated with or endorsed by them. This is a proof
of concept for consoles you own. The authors take no responsibility for
what you do with it.
