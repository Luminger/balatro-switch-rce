# Arco

Image notes for Arco (`0100E6601ACB6000`). The launcher itself is the
shared tree under `src/`; what is specific to this title lives in two
places only, its entry in [`games.py`](../../games.py) and its profile in
[`src/launcher/offsets.lua`](../../src/launcher/offsets.lua).

## Origin

Ported by
[figurophobia/arco-switch-rce](https://github.com/figurophobia/arco-switch-rce),
originally as a separate launcher tree vendored under `games/arco/`. That
tree was a copy of an earlier revision of the Balatro launcher and has been
removed; the recovered offsets now drive the shared launcher. The port's
hardware verification (Switch 1 and Switch 2 in compatibility mode) covers
the *pre-convergence* code.

## Images

| Game version  | Title ID           | `present`  | `got_memcpy` | nnSdk                 |
| ------------- | ------------------ | ---------- | ------------ | --------------------- |
| v0 Base       | `0100E6601ACB6000` | `0x2cb800` | `0x550c18`   | 14.3.1.0              |
| v1.2.0 Update | `0100E6601ACB6800` | `0x2cb800` | `0x550c18`   | 14.3.1.0 (byte-equal) |

The base and the update ship byte-identical `main` and `sdk` NSOs, so one
profile (`arco-v0+v1.2.0`) covers both.

## The nnSdk is close to Balatro 1.0.1f's, but not identical

The port's note claimed byte-identity with Balatro 1.0.1f's nnSdk, with
every gadget at the same address. That is *mostly* true and the difference
matters, so the profile is kept separate rather than aliased onto Balatro's:

- 24 of the 30 offsets are identical, including every nifm and nn::socket
  veneer and all three fiber gadgets.
- `memcpy`, `ctx_restore`, `ctx_save` and `fp_capture` all sit exactly
  `0x10` later than in Balatro 1.0.1f.
- Both profiles nevertheless declare the *same* `memcpy_head` bytes, and
  one byte sequence cannot be at both `0x5947b0` and `0x5947c0` in an
  identical image.

The port's own comment explains the `memcpy` case as a linker difference
(Balatro's GOT slot resolves to the thunk, Arco's to the real body 16 bytes
in, verified live against the runtime GOT target), but that does not explain
the three gadget offsets. The numbers are most likely right, having been
re-derived by signature scan against `arco_sdk.bin`; the *claim* is what is
wrong. Settling it needs the Arco images run through
`test/test_ffi_call.py` (`LAUNCHER_FLAT_DIR`), which is the gate that
already proves Balatro's two profiles byte-for-byte.

## Open items

- **`conf.lua` shadowing is unverified here.** The port shadowed only
  `main.lua` and created a window at a guessed 1280x720. The shared
  launcher ships both entry points and requests window 0x0, which is what
  makes LÖVE use the console's native resolution.
- **The current launcher has never run on this title**, and this image
  declares no `svc_wait`/`svc_signal` offsets, so the cross-thread
  primitives are unavailable on it rather than guessed at.
- Arco's save is **4 MiB data / 1 MiB journal**, the smallest of the
  supported titles. The payload is ~320 KB, so there is room, but the
  append-only log lives in that budget too.

## Build

```sh
python3 build.py --game arco -o love2d-arco.zip
```

The output carries `.arco/conf.lua`, `.arco/main.lua` and the launcher
under `.arco/launcher/`, with generated `.nx_save_meta.bin` for
`0100E6601ACB6000` (4 MiB data / 1 MiB journal, as observed on a vanilla
Arco save) and a zero account UID. Copy it to `JKSV/Arco/` on the SD card
and restore; the restore wipes the current Arco save.
