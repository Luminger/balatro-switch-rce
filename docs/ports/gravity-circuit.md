# Gravity Circuit

Image notes for Gravity Circuit (`01008D9019128000`). The launcher itself
is the shared tree under `src/`; what is specific to this title lives in
two places only, its entry in [`games.py`](../../games.py) and its profiles
in [`src/launcher/offsets.lua`](../../src/launcher/offsets.lua).

## Origin

Ported by
[figurophobia/GravCirc-Switch-rce](https://github.com/figurophobia/GravCirc-Switch-rce),
originally as a separate launcher tree vendored under `games/gravcirc/`.
That tree was a copy of an earlier revision of the Balatro launcher, so it
has been removed: the offsets recovered by the port are what mattered, and
they now drive the shared launcher. The port's hardware verification
(Switch 1) covers the *pre-convergence* code.

## Images

| Game version | Title version | `present`  | `got_memcpy` | nnSdk                 |
| ------------ | ------------- | ---------- | ------------ | --------------------- |
| 1.0.0        | v0            | `0x239360` | `0x51a6e8`   | 14.3.1.0              |
| 1.2.1        | v655360       | `0x289c40` | `0x54d9e0`   | 14.3.1.0 (byte-equal) |

The nnSdk NSO is byte-identical between the two builds, so both profiles
share one SDK offset table and only the main module's two RVAs differ. One
archive therefore boots both; `resolve.lua` picks the profile whose
`present` prologue is actually in memory.

## Open items

- **`thunk_ptr` has two declared encodings.** The port shipped two accepted
  byte strings for this gadget, but a byte-identical SDK has exactly one
  sequence at one address, so at most one of them is real. Both are kept as
  a per-profile `signatures` override, which means the guess cannot widen
  the gate any other image is held to. Narrowing it to the true encoding
  needs the GC SDK image run through `test/test_ffi_call.py`
  (`LAUNCHER_FLAT_DIR`).
- **`conf.lua` shadowing is unverified here.** The port shadowed only
  `main.lua`, on the assumption that `conf.lua` loads before the save is
  mounted, and created a window at a guessed 960x540. The shared launcher
  ships both entry points and requests window 0x0, which is what makes LÖVE
  use the console's native resolution. This is proven on Balatro and needs
  confirming on this title.
- **The current launcher has never run on this title.** Worker threads, the
  shared-memory transport and the locked filesystem all postdate the port.
  Note that this image declares no `svc_wait`/`svc_signal` offsets, so the
  cross-thread primitives are simply unavailable on it rather than guessed
  at; recovering them is what would enable the threaded services here.

## Build

```sh
python3 build.py --game gravity-circuit -o love2d-gravcirc.zip
```

The output carries `.Gravity Circuit/conf.lua`, `.Gravity Circuit/main.lua`
and the launcher under `.Gravity Circuit/launcher/`, with generated
`.nx_save_meta.bin` for `01008D9019128000` and a zero account UID. Copy it
to `JKSV/Gravity Circuit/` on the SD card and restore; the restore wipes
the current Gravity Circuit save.
