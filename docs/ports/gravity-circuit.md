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

The exact-image regression gate now checks both main image SHA256 hashes and
the shared SDK hash. It verifies both `present` heads, confirms each
`got_memcpy` RVA is the main image's `memcpy` relocation, resolves every
declared NIFM/socket, account, service, filesystem, applet, light-event and
thread function RVA to its SDK export, and checks all declared native-call
gadget bytes plus the worker timer and sleep exports. The SDK contains the
first `thunk_ptr` and `launder` encodings; the profile overrides now accept
only those recovered variants. The exact `system_tick` and `thread_sleep`
RVAs replace the previous fallback byte-gate mismatch.
The gate also follows the SDK `Register`, `Find`, and `Unregister` wrappers
through their GOT entries to `MountTable` methods and decodes the common
`save_mount_head` address from all three wrappers. A live read-only check on
Gravity Circuit 1.2.1 followed that address and found the circular `rom` and
`save` mounts; the 48 checked SDK code ranges matched the exact dump in
memory.
Run it with `LAUNCHER_GC_FLAT_DIR=/path/to/gc-flat` where `base/` and `update/`
each contain `main.flat.bin` and `sdk.flat.bin`.

## Open items

- **The generic `frame_call4` gadget is not available in this SDK.** The only
  four-argument candidate is inside `nn::friends::AddFacedFriendRequest`; it
  dispatches through the first argument's vtable and reduces the return to a
  32-bit value. It cannot provide the generic function-pointer call contract
  used by `frames.lua`, so that feature remains unavailable. All declared GC
  offsets are exact-image checked, and the shared SDK code plus mount list
  have also been verified in a live Gravity Circuit 1.2.1 process.

## Build

```sh
python3 build.py --game gravity-circuit -o love2d-gravcirc.zip
```

The output carries `.Gravity Circuit/conf.lua`, `.Gravity Circuit/main.lua`
and the launcher under `.Gravity Circuit/launcher/`, with generated
`.nx_save_meta.bin` for `01008D9019128000` and a zero account UID. Copy it
to `JKSV/Gravity Circuit/` on the SD card and restore; the restore wipes
the current Gravity Circuit save.
