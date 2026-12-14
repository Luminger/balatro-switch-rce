# Gravity Circuit

Image notes for Gravity Circuit's Western eShop application
(`01008D9019128000`, Plug In Digital) **and** Japanese publishing edition
(`010030F01AF7E000`, Oizumi Amuzio). The exact Japanese image below came
from a physical cartridge. [Japanese title metadata](https://tinfoil.io/Title/010030F01AF7E000)
links this app ID to the JP digital store, and the
[publisher lists package and download editions](https://www.o-amuzio.co.jp/games/gravity-circuit/index.html).
An untested JP download or later update still needs to match the pinned
**code image**; a title ID alone is not proof of byte identity.
The launcher is one shared tree under `src/lua/`; edition-specific metadata
lives in [`build/games.py`](../../build/games.py) and exact-image profiles in
[`src/lua/launcher/offsets.lua`](../../src/lua/launcher/offsets.lua).

## Origin

Ported by
[figurophobia/GravCirc-Switch-rce](https://github.com/figurophobia/GravCirc-Switch-rce),
originally as a separate launcher tree vendored under `games/gravcirc/`.
That tree was a copy of an earlier revision of the Balatro launcher, so it
has been removed: the offsets recovered by the port are what mattered, and
they now drive the shared launcher. The port's hardware verification
(Switch 1) covers the *pre-convergence* code.

## Images

| Edition              | App ID             | Profile / version   | `present`  | `got_memcpy` | nnSdk         |
| -------------------- | ------------------ | ------------------- | ---------- | ------------ | ------------- |
| Western eShop        | `01008D9019128000` | v0 image (1.0.0)    | `0x239360` | `0x51a6e8`   | 14.3.1.0      |
| Western eShop        | `01008D9019128000` | v655360 (1.2.1)     | `0x289c40` | `0x54d9e0`   | same SDK      |
| Japan (cart-derived) | `010030F01AF7E000` | v0 image (1.0.8)    | `0x239370` | `0x51a6e8`   | same SDK SHA  |

The dumped Japanese `main` image is **not** the Western eShop main: its
SHA-256 differs from both eShop pins. Its SDK SHA-256 is identical to the
existing GC SDK, so all three profiles share one SDK offset table. The first
16 bytes of `love.graphics.present` are identical on the Western base and
the Japanese cartridge but begin 0x10 bytes apart. The ONE image selection
in `resolve.lua` checks their first differing instruction at function +0x64
before calculating an ASLR module base. This avoids the
old, false Western selection, which refused the Japanese image as misaligned.
Image code, **not** a save label or displayed game version, picks a profile.

The exact-image regression gate checks the Western base/update and
cartridge-derived Japanese main SHA-256 pins plus the shared SDK hash. It
verifies each `present` head (and the disambiguating tail), confirms each
`got_memcpy` RVA is the main image's `memcpy` relocation, resolves every
declared NIFM/socket, account, service, filesystem, applet, light-event and
thread function RVA to its SDK export, and checks native-call/frame code
OFFLINE against private exact images. At runtime the profile is selected
once by the main anchor plus its SDK GOT/code anchor; no native subsystem
compares individual gadget bytes. Worker timer and sleep RVAs come directly
from that selected profile.
The gate also follows the SDK `Register`, `Find`, and `Unregister` wrappers
through their GOT entries to `MountTable` methods and decodes the common
`save_mount_head` address from all three wrappers. A live read-only check on
Gravity Circuit 1.2.1 followed that address and found the circular `rom` and
`save` mounts. Earlier research checked the SDK code ranges in that live
process; the current launcher does not repeat those per-gadget checks.
Run the Western eShop exact-image gate with
`LAUNCHER_GC_FLAT_DIR=/private/gc-flat` (`base/` and `update/` image pairs).
For the Japanese image use `LAUNCHER_GC_JAPAN_FLAT_DIR=/private/jp-flat`:
the user-owned `main.flat.bin` and `sdk.flat.bin` must match their pinned
hashes. An optional private `control.nacp` checks the independently parsed
app ID and save sizes. None of those inputs are tracked.

The locally tested Western eShop base NSP displayed **1.0.1** while loading
the pinned v0 code image; a displayed version is not an executable signature.
The Japanese cartridge displayed **1.0.8**. Both editions passed the shared
launcher in the patched emulator: worker-hosted RPC and FTP, main/worker
image-profile checks, native calls, account survey, 128 KiB FTP stress and
focus-triggered rebind. The Japanese cartridge's control metadata declares a
**4 MiB data / 1 MiB journal** save, versus the Western edition's
**16 MiB / 16 MiB**, so it needs a separate archive despite an identical
payload and `.Gravity Circuit` save prefix. Emulator success is not a
hardware verification of the Japanese-edition launcher.

The Japanese cartridge (v1.0.8) has since run the shared launcher on a
Switch OLED: image identity, every native probe including the frame backend
and raw-SVC threads, a missing module as an ordinary error, worker-hosted
RPC and FTP, the pushed log with the main thread held up, the `loverce`
gate, and the play-the-game stick (either stick held down gives the title
to the game; nothing held, or buttons held, gives the launcher).

The small journal matters to anything that writes this save from outside
the title: the whole payload written in one uncommitted pass overflows it
and is rolled back. Committing every few files works.

## Open items

- **There is no direct GC `frame_call4` gadget.** The candidate in
  `nn::friends::AddFacedFriendRequest` reduces its result to 32 bits. Instead,
  `frames_ctx.lua` uses four SDK fragments from the selected profile per call:
  a context-pointer loader, GP register pop, partial context restore (skipping
  `x18`/`x19`), and an indirect call that stores the full 64-bit `x0`. The
  actual Lua-built frame ran two consecutive SDK `memcpy` calls against the
  pinned GC SDK in Unicorn: both copies succeeded, both returned high-address
  pointers intact, and `x18` retained its per-thread sentinel. The emulator's
  `frames` probe **only reports profile-driven construction**; it does
  not spawn a native frame thread. The separate, mandatory `threads` probe
  does: it spawns raw-SVC kernel threads that execute those frames with no
  interpreter, and both editions passed it in the patched emulator. The
  Japanese cartridge also passed it on an OLED; **the Western edition has
  not been run there.** The shared SDK code and mount list have
  separately been verified in a live Gravity Circuit 1.2.1 process.
- **The Western 1.2.1 eShop update was not available for a local emulator rerun.**
  Its exact-image profile and the porter's live observations remain the
  evidence for that patch.

## Build

```sh
python3 build/build.py --game gravity-circuit      -o love2d-gravcirc-eshop.zip
python3 build/build.py --game gravity-circuit-japan -o love2d-gravcirc-japan.zip
```

Both outputs carry the **same** `.Gravity Circuit/` launcher payload. Their
JKSV metadata differs: the Western archive names `01008D9019128000` with a
16 MiB/16 MiB save, while the Japanese archive names
`010030F01AF7E000` with a 4 MiB/1 MiB save. Account UID is zero in both.
Use the archive for the edition being restored; either JKSV restore replaces
that edition's existing progress. On the tested Japanese cartridge, its romfs `conf.lua`
loads before the save, so shared `main.lua` opens the window before booting
the common console.
