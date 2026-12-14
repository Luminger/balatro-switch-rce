# Arco

Image notes for Arco (`0100E6601ACB6000`). The launcher itself is the
shared tree under `src/lua/`; what is specific to this title lives in two
places only, its entry in [`build/games.py`](../../build/games.py) and its profile in
[`src/lua/launcher/offsets.lua`](../../src/lua/launcher/offsets.lua).

## Origin

Ported by
[figurophobia/arco-switch-rce](https://github.com/figurophobia/arco-switch-rce),
originally as a separate launcher tree vendored under `games/arco/`. That
tree was a copy of an earlier revision of the Balatro launcher and has been
removed; the recovered offsets now drive the shared launcher. The port's
hardware verification (Switch 1 and Switch 2 in compatibility mode) covers
the *pre-convergence* code.

## Images

| Game version  | Title ID           | `present`  | `got_memcpy` | nnSdk / evidence                     |
| ------------- | ------------------ | ---------- | ------------ | ------------------------------------ |
| v0 Base       | `0100E6601ACB6000` | `0x2cb800` | `0x550c18`   | 16.2.6; locally SHA-gated           |
| v1.1.0 Update | `0100E6601ACB6800` | `0x2cb800` | `0x550c18`   | Same main/SDK NSO build IDs as base |
| v1.2.0 Update | `0100E6601ACB6800` | `0x2cb800` | `0x550c18`   | 16.2.6 per porter; no local image    |

One profile (`arco-v0+v1.2.0`) covers the base; the locally tested v1.1.0
update selects it by matching identity bytes, and the porter reports the
v1.2.0 update ships byte-identical base/v1.2.0 NSOs. That update was not part
of this local image set and has not been rerun here.

The supplied v0 `main`/SDK flattened images match both SHA-256 pins in
`test/test_ffi_call.py` and pass its native-call gadget gate. The supplied
v1.1.0 update reports the same `main`/SDK build IDs as v0 in the emulator;
this is not a full-byte comparison of its decrypted NSOs. The profile
records the timer and cross-thread primitives, filesystem save
entry points, service/account/light-event exports, and native frame/thread
gadgets from this image. `frame_call4` reads its target at effective table
offset `0x78` (Balatro **1.0.1o** uses `0x80`; **1.0.1f** also uses `0x78`),
so the frame builder uses the per-image slot. The main and SDK are identified
once at boot; the other SDK offsets come from that selected Arco profile,
without per-function byte guards. The mount-list sentinel is at SDK RVA
`0xce7848`, the address used by the SDK's `Register`, `Find`, and `Unmount`
wrappers. The live list contains `save` and `rom` nodes with valid links.

Worker offsets recovered from the SDK are `system_tick=0x12fc00`,
`thread_sleep=0x12fd90`, `svc_wait=0x15f2d8`, and `svc_signal=0x15f2e0`.
The first barrier candidate is `0x12b004`; the scan limit is the text segment
size, `0x5e78e0`.

## The nnSdk is close to Balatro 1.0.1f's, but not identical

The port's note claimed byte-identity with Balatro 1.0.1f's nnSdk, with
every gadget at the same address. That is *mostly* true and the difference
matters, so the profile is kept separate rather than aliased onto Balatro's:

- Most of the initially compared offsets match, including every nifm and
  nn::socket veneer and all three fiber gadgets. A native `rp++` scan also
  found the same complete `frame_call4`, four supporting frame/thread
  fragments, and `0x78` dispatch slot in Balatro 1.0.1f.
- `memcpy`, `ctx_restore`, `ctx_save` and `fp_capture` all sit exactly
  `0x10` later than in Balatro 1.0.1f.
- Both profiles nevertheless declare the *same* `memcpy_head` bytes, and
  one byte sequence cannot be at both `0x5947b0` and `0x5947c0` in an
  identical image.

Both pinned SDKs now pass `test/test_frame_direct.py`: the actual Lua-built
frames make two SDK `memcpy` calls in Unicorn, return full-width pointers and
preserve `x18`. Live emulator probes report the selected profile and frame
backend but do not execute a native frame thread for either image.

The port's own comment explains the `memcpy` case as a linker difference
(Balatro's GOT slot resolves to the thunk, Arco's to the real body 16 bytes
in), but that does not explain the three gadget offsets. The **base**
`main` and SDK now match the pinned exact-image hashes and all Arco gadget
bytes in `test/test_ffi_call.py`. They should not be aliased onto Balatro's
SDK table merely because most offsets happen to coincide.

## Open items

- **`conf.lua` shadowing is unverified here, and no longer matters.** The
  save's `conf.lua` only runs the game's own, so the title starts with
  Arco's configuration whether it reads the save's file or the game's. The
  shared `main.lua` opens a native-size window when that configuration
  left none.
- **The unified worker path still needs a hardware pass on this profile.**
  The image-specific timer, sleep and synchronization entries are now
  recorded from the matching NSOs. The v0 and v1.1.0 builds each passed
  worker-hosted RPC **and** FTP, main/worker signature and native-call probes,
  read-only account survey, 128 KiB FTP stress and focus-triggered rebind in
  the patched emulator. Emulator success is not a device result.
- **v1.2.0 has not been independently checked with an image supplied here.**
  The available update was v1.1.0 (title version v262144), not v1.2.0
  (v327680). Its executable identity must not be inferred solely from
  the v1.1.0 result.
- Arco's save is **4 MiB data / 1 MiB journal**, tied with Gravity Circuit
  (Japan) for the smallest of the supported titles. The payload is ~320 KB,
  so there is room, but the
  append-only log lives in that budget too.

## Build

```sh
python3 build/build.py --game arco -o love2d-arco.zip
```

The output carries `.arco/conf.lua`, `.arco/main.lua` and the launcher
under `.arco/launcher/`, with generated `.nx_save_meta.bin` for
`0100E6601ACB6000` (4 MiB data / 1 MiB journal, as observed on a vanilla
Arco save) and a zero account UID. Copy it to `JKSV/Arco/` on the SD card
and restore; the restore wipes the current Arco save.
