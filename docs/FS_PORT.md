# Experimental Balatro FS acquisition port

This optional module ports the CivSwitchFS filesystem acquisition sequence to
the Balatro savedata launcher. The launcher still starts as a userland Lua REPL
and FTP service. `main.lua` loads `bl.fs_acquire` behind protected calls and
registers `BL.fs`; **no FS race starts at boot**. A race starts only after an
explicit `BL.fs.run()` call. Automatic start is disabled even if a stale
`bl_fs_auto` file is present.
The inherited schedule has **11 active workers across 13 role plans**; two
filler roles are built but inactive.
This package permits **one tracked FS attempt per game launch**. It records
when an alternate reservation order might be useful, but does not silently
run another race. An additional attempt is a separate console-risk decision.

**Status:** source and package checks pass offline. No Balatro FS wave, worker
chain, cmd-51 save open, PID promotion, or cleanup verdict has been tested on
Switch 2 hardware. This is not yet a demonstrated FS-permission fallback.
The previously installed plain launcher save is a separate, unlaunched
artifact. The port includes no kaiHEN bootstrap or reboot persistence chain.

## Image and account gates

The FS port currently accepts only the owned cartridge-base `1.0.1f` SDK map
(also identified by `0.9.2i-FULL` metadata when the code bytes match). It
checks the launcher's resolved code profile and the exact bytes at every SDK
entry point used before making native calls. An unknown or `1.0.1o` update
image is **refused without scanning**: no verified mapped size or exact update
SDK image is available for that path. The installed update on the owner's
console has not been dumped. A new image requires its own map and tests.

`fsp-srv` cmd 51 needs Balatro's nonzero AccountUid. A zero UID targets common
savedata, not the selected user. The generic archive therefore has **no user
identity** and cannot begin acquisition. For a private install, bind it to a
verified JKSV backup of the selected Balatro Account save:

```sh
python3 build.py -o work/BL-FS-generic.zip
python3 tools/prepare_fs_save.py \
  --generic work/BL-FS-generic.zip \
  --existing-backup /path/to/selected-balatro-backup.zip \
  --output work/BL-FS-private.zip
```

The binder validates the JKSV metadata and writes the selected UID to
`.lovegame/bl_fs_user.hex` in the **private** ZIP. The payload reads that file
through LÖVE, sends the UID in cmd 51's raw attribute structure, then requires
the opened save's marker bytes to match exactly before creating `/hole`. Keep the
private ZIP out of a public PR or release. A missing, zero or malformed UID,
or a save without the marker, refuses before scratch writes.

## What was checked offline

- The pure encoder, cache-plan and layout reference files are byte-identical
  to the CivSwitchFS source used for vector generation. `test/fs_port_host.lua`
  checks the vectors and IPC/frame layouts under LuaJIT; `test/fs_port_boot.lua`
  executes the actual `conf.lua`/`main.lua` hook with host stubs, including
  payload-import failure. `build.py` runs both suites, LuaJIT syntax checks,
  existing launcher tests and metadata tests before packing.
- The worker capture gadget was checked against the owned 1.0.1f SDK bytes:
  it stores to `[x19,#0x10]`. Frames point `x19` 0x10 bytes before each result
  slot. The initial frame SP now has at least 0x1D000 bytes of downward room
  in its allocated buffer. These checks validate geometry, **not worker
  execution**.
- Cmd 51 encodes `{u8 User space, pad[7], FsSaveDataAttribute}` as a raw CMIF
  input. It does not pass the attribute as an X descriptor. The port obtains
  `fsp-srv` through `sm:` RegisterClient/GetService; it does not pass a service
  name to the kernel named-port syscall. Transport errors cannot be decoded
  as successful stale request buffers.
- Profile-path construction is checked after the actual Lua payload scatter,
  including zero-based start and end offsets. Cache-header copies preserve
  the full state later promotion and retirement require.
- Early session/infrastructure failures close acquired handles. An unjoined
  worker leaves potentially used reservation handles open and produces an
  unknown-state verdict. A safe verdict requires primary cleanup and an
  independent `/hole` absence/close check. A retained endpoint is marked
  active before late promotion steps and must pass owner/identity retirement
  checks before close. A preflight refusal made before scratch writes reports
  *not started* and permits a corrected retry.
- Both generic and private save archives include the original CivSwitchFS
  MIT notice alongside the existing font license.

These host checks cannot prove the timing race, FS server heap layout,
multi-threaded IPC behavior or hardware cleanup. The FS server image is not
available for direct 23.0.0/23.0.1 byte comparison. The unchanged boot-package
metadata supports expecting a similar FS build across those versions, but it
does not prove binary identity. There is no runtime firmware-version gate, so
the operator must establish the firmware before any test. Older firmware is
unsupported; a wrong FS layout can fault the server.

## Device test boundary

Restoring a private ZIP replaces the selected Balatro save. Preserve and
read back an original JKSV backup first. A savedata restore or a successful
launcher boot would prove only the entry vehicle; the FS claim needs an
explicit, bounded hardware run with recorded worker, alias, promotion and
cleanup results. Do not infer FS permissions from a userland RPC listener or
from `fsp-srv` appearing in the game's NPDM. The FS race has documented
brick risk; the console owner's separate test decision is required.

## Provenance

The acquisition implementation is adapted from the CivSwitchFS core in
[s8n/CivSwitchFS-kaiHEN](https://github.com/s8n/CivSwitchFS-kaiHEN/tree/slop/src/core),
which builds on [ItsNerisma/CivSwitchFS](https://github.com/ItsNerisma/CivSwitchFS).
See `docs/FS_PORT_NOTICES.md` for the source boundary and MIT notice. The
Balatro launcher is GPL-3.0.
This PR carries no private UID, console save, game binary or raw NAND data.
