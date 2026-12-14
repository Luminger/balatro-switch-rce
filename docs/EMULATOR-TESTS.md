# Emulator integration tests (private inputs)

## Compatibility is a gate, not an assumption

Community [Balatro](https://emurank.com/en/games/balatro-nintendo-switch)
and [Gravity Circuit](https://emurank.com/en/games/gravity-circuit-nintendo-switch)
reports show Eden gameplay on Android; they do not prove this Linux build
runs the save-shadow launcher or native worker chain. The opt-in shell offers
the Ryujinx-derived runtime and the runner first requires an unchanged title
to load and emit a patch-specific readiness event. On a private Linux host,
**Balatro 1.0.1f/1.0.1o, Arco v0/v1.1.0 and Gravity Circuit Western v0
code/Japanese 1.0.8 passed** their baselines, image-profile attestation,
native-chain gates, worker-served RPC (with main-target eval), FTP and service-hosting checks using
the OpenGL backend. The user-supplied Arco base and GC Japanese-edition
cartridge `main`/SDK images also match private exact-image SHA-256 gates.
Gravity Circuit's Japanese edition has a distinct application and `main`
image, although its SDK is byte-identical to the Western build. A Vulkan
run under a virtual display instead reported a host graphics failure;
that run was **not**
counted. Western GC eShop 1.2.1 and Arco v1.2.0 were not locally provided for
emulator reruns. A title name in a compatibility list is not a pass.

The repository ships **only the test runner and a minimal emulator source
patch**. It does not contain, download, name or install any game's program
files, Nintendo keys, firmware, user saves, account IDs or emulator profiles.
Provide your own legally obtained content.
Nothing under `.emulator-local/` is tracked. Keep the profile JSON and all
run evidence there or in a separate private directory; never commit them.

## Provision once, outside the repository

1. Install a supported emulator (the Linux `nix develop .#emulator` shell
   offers the **session-fixed** Ryujinx-derived emulator, Xvfb and ordinary
   build/test tools). The patch is applied at build time to the MIT-licensed
   upstream source; no emulator source tree or binary is vendored here.
   The `.#emulator` shell puts that `bin/Ryujinx.sh` on `PATH`, and the
   runner uses it for **every** profile, so two profiles cannot drift onto
   different emulator builds. A profile never names an emulator; set
   `$LAUNCHER_EMULATOR` only for a deliberate one-off override.
   This runner uses its `--root-data-dir` launch interface. Reports of
   Balatro and Gravity Circuit running on Eden exist, but those are mostly
   Android gameplay reports, not a Linux launcher/RPC result; Arco's
   available base and v1.1.0 images were separately tested here.
2. In your own **stopped** emulator template, install the title and selected
   patch, import your own keys and firmware and create a valid account/save
   container for the title. Do this yourself in the emulator UI; this tool
   neither imports nor installs those materials. One template per patch is
   simplest. If a patch selection changes, re-provision its template rather
   than attempting to mutate a run. Configure graphics/display and guest
   networking so RPC and FTP are reachable from the host.
3. Point a private JSON profile at each case's prepared template, the user-owned
   emulator binary, image, keyset and firmware archive. The keyset/archive
   paths are **presence checks**, not instructions to install them: installed
   contents must already be in the template. The case additionally names
   the template-relative locations of its installed keys, system content and
   save slot(s). Some emulators use two alternating save slots; enumerate
   both in `save_relatives` so the launcher reaches whichever is current.
   `rpc_host` is the address the running guest exposes to the
   host; it is not assumed to be localhost.

The schema is shown with placeholders, **not real content filenames**:

```json
{
  "runs": ".emulator-local/runs",
  "keys": "/private/user-keyset",
  "firmware": "/private/user-firmware-archive",
  "cases": {
    "balatro-base": {
      "game": "balatro",
      "image": "/private/user-game-image",
      "image_sha256": "<64 lowercase hex characters from your private image>",
      "template": "/private/stopped-template-for-this-patch",
      "save_relatives": ["private/save-slot-one", "private/save-slot-two"],
      "keys_relative": "private/installed-keyset",
      "system_content_relative": "private/installed-system-content",
      "emulator_log_relative": "private/emulator-log",
      "title_label": "1.0",
      "profile": "balatro-1.0.1f",
      "rpc_host": "127.0.0.1",
      "rpc_mode": "worker",
      "ftp_mode": "worker",
      "baseline_ready_pattern": "SurfaceFlinger CreateLayerFromId: Creating layer 2"
    }
  }
}
```

All relative paths in the profile resolve relative to the **private JSON
file**, except the four `*_relative` paths, which resolve inside each
case's user-supplied emulator template (and the disposable clone). The
profile rejects symlink/path traversal out of the clone. Each case can
select a different stopped, patch-matched template; `run-all` clones each
one independently. Set `image_sha256` from your own private image and
`title_label` to the emulator's title display version (without its leading
`v`); both are checked before accepting a run. Gravity Circuit's Japanese
edition uses `game: "gravity-circuit-japan"` and **its own** provisioned save
slots; the Western edition uses `game: "gravity-circuit"`. The Japanese
profile is pinned to the cartridge-derived 1.0.8 image, not all JP releases.
They must not share a title profile just because the save identity is the same. The
profile also pins the
native image identifier independently via RPC. Every supported image hosts
RPC and FTP in dedicated workers; `rpc_mode`/`ftp_mode` are `worker` (or
`either`), and the probe records the serving VM so a run cannot pass
without the threaded service. Set `baseline_ready_pattern` to a known-positive
log event from **that patch's untouched title**, after title load (for the
example, an actual display layer). The title-load line alone is refused as
a readiness oracle. A missing event fails by the case timeout; the runner
does not substitute a fixed sleep or report success from a blank emulator.

## Run

Use an existing desktop display, or pass `--headless` to have the runner
start a **private** virtual display for the run and remove it afterwards.
It does not take over an existing X server. If Vulkan on a virtual display
fails its vanilla title baseline, choose the OpenGL host backend in your
private emulator template; do not turn off that failure gate.

```sh
nix develop .#emulator -c python3 build/emulator_test.py \
  --profile .emulator-local/profile.json plan
nix develop .#emulator -c python3 build/emulator_test.py \
  --profile .emulator-local/profile.json --headless run balatro-base
nix develop .#emulator -c python3 build/emulator_test.py \
  --profile .emulator-local/profile.json --headless serve balatro-base
```

`serve` boots one case's launcher the same way and then leaves it up, so
`loverce` or anything else can talk to it on the case's `rpc_host`. It stops
on interrupt, or after `--for SECONDS`.

A run refuses to start while something already listens on the RPC or FTP
port: an emulator left over from an interrupted run would otherwise be
tested in place of the one being started.

`run-all` runs every declared case independently. Every run clones the
**stopped** template to a new untracked directory. It first boots the
**unchanged** title and waits for the application/version **and** configured
readiness event; otherwise an emulator/profile failure cannot be blamed on
the launcher. It then builds the correct archive, checks its fingerprint,
installs *only* its launcher members into the clone's declared save slots (not
JKSV metadata), relaunches, and requires **all** of these observations:

- emulator log identifies the application ID **and title display version**;
- RPC `attest` returns the built archive fingerprint. Main-state eval names
  the image/game, verifies serving state, native preflight, display and
  arithmetic; `ping` confirms RPC hosting mode and main confirms FTP mode;
- separate read-only live probes report the single main/SDK profile selected
  at boot in main **and** RPC worker VMs, invoke scratch-buffer `memcpy` in
  both VMs, classify the
  running save, resolve the frame backend, spawn raw native threads that
  run a frame with no interpreter (the `threads` probe), bind the
  address-arbiter primitives, read mount nodes, list accounts, and
  initialize/close a filesystem service; missing features must match the
  independent per-image feature matrix rather than silently skip;
- RPC checks the error codes, finite instruction quota, module load/stage,
  journal, opener and ordered pipelined replies;
- FTP tests two simultaneous control sessions, listing and size, traversal
  refusal, multiple data chunks (16 KiB by default), read/write/delete and
  cross-VM filesystem visibility.

The `frames` probe returns its selected backend (`direct` or `context`) and
`executed=false`: it only constructs a frame. The `threads` probe is what
actually EXECUTES one: it runs `launcher.thread_demo`, which spawns two raw
`svcCreateThread` kernel threads (the nn::os wrapper hangs), each running a
frame of `memcpy`+`system_tick` with no interpreter in the loop, pins them
to one core at contiguous priorities, joins them and verifies each copy and
tick took effect. `validated (2)` means both native threads ran and were
joined. Separate fixture-gated tests
`test/test_frame_direct.py` (Balatro 1.0.1f / Arco) and
`test/test_gc_frame_ctx.py` (GC) replay the **actual Lua-built frames** through
private exact SDK code in Unicorn, executing real `memcpy` twice and checking
full-width pointer results. Neither offline replay nor profile selection is a
hardware/native-thread execution claim.

The emulator log is read at the case's `emulator_log_relative` (a file or
log directory), not assumed to be on stdout; the runner removes any copied
old logs from its disposable clone before boot so a stale success cannot
count. A successful socket connect, UI screenshot or emulator startup alone is
**not a pass**. Failure evidence (baseline/launcher logs, build output,
per-phase/probe timings and `verdict.json`) remains in the private run
directory, and the runner stops
only the emulator process it started. If the guest's services are not exposed
to the host, report an infrastructure failure, not a launcher success. Do
not reuse a possibly corrupted run directory; create a fresh clone.

### Additional gates and timing

Every run also proves the clocks from outside the image. It reads
`love.timer`, the launcher's uptime and wall time, and `os.time()`,
`os.date()` and `os.clock()` in the worker and in main, several times across
a one-second window, and fails unless they form one monotonic timeline that
advances at the host's rate and the wall clock is the host's (plus the
clone's configured `system_time_offset`). libc's own clock would not pass
this: it is seconds since boot on most supported SDKs.

When a `loverce` binary is available (`$LOVERCE`, a release build under
`src/rust/target/`, or `PATH`), the run also drives it against the image and
compares every answer with the Python client's: `status`, `run` in the
worker and in main, a payload, `--time`, a runtime error, `stage` into the
worker only, and the account survey (`slots`). The installer's write path is not
reached: the template has one account and the emulator reports no save as
locked, so `install` refuses rather than guess which slot is in use.

`--rebind` sends a single focus/wake event, requires an independent rebind
log, and verifies that both RPC and FTP come back. `--stress-io` raises the
FTP transfer to 128 KiB. These are opt-in so the default still exercises
multiple SDK data chunks without repeatedly spending time on stress volume.

`--passthrough [CHORD]` (default `ls_down`; e.g. `rs_down` or
`ls_down+rs_down`) checks that a chord at boot gives the title to the game.
It stages the launcher as usual, then launches with the chord held: the
clone's keyboard player is enabled, the window is given input focus and
`xdotool` holds the mapped keys (left stick down is `S`, right stick down is
`K` in the template) through boot. A button (`zl`) is the negative control:
the launcher's chords are stick directions only, so that run must fail, and
does. The run passes only on what each side leaves behind:

- the launcher's RPC port stays shut for 45 s (it serves about ten seconds
  after the title loads), and the emulator never sees it bound;
- no launcher log or phase file appears in any save slot - the launcher
  writes both on every boot, and a hand-over that failed writes why;
- the guest framebuffer, captured by the emulator, is neither the
  launcher's console nor blank. It is kept in the private run directory for
  review. Files the game changed in its save are recorded when it changes
  any; not every game does at startup.

An earlier version of this check watched the RPC port for eight seconds
after a readiness line that the launcher prints too. It passed while the
launcher was still starting, and the feature it vouched for had never
worked: `love.filesystem.mount` refuses the game's source, so the game's
`main.lua` was never reached. A normal run (no chord) is the negative
control: the launcher serves. `xdotool` comes from the `.#emulator` shell.

The emulator reports any held key to the title from the first frame. A
console does not: there a *button* that is down when the title starts stays
unreported until it is released, and only a held stick comes through. That
is why chords are stick directions and nothing else, and it cannot be seen
here: the emulator would report a held button just as readily.
`--deep-account` separately exercises account session reuse, profile open,
nickname and save-space queries **after** the network checks. Two separate
faults were isolated:

- The stock Ryujinx-derived 1.3.3 emulator leaves closed `acc:u0` sessions
  in its common server: its closed-session branch is conditional on a
  service-manager factory, but the common server has none. Two identical,
  harmless account-count requests on successive sessions return success
  then hang. This is an emulator
  fault, **not** a difference between the Balatro images: both now declare the
  same account offsets. The one-line
  [`build/ryubing-closed-session.patch`](../build/ryubing-closed-session.patch)
  removes this spurious condition; `flake.nix` builds the patched emulator
  and provides it in `.#emulator` without shipping the emulator binary.
- With that emulator fault removed, save-space IPC exposed a **launcher
  defect**: the path pointer descriptor declared only the short string's
  length, while `nn::fssrv::sf::Path` is always 0x301 bytes. The emulator
  crashed casting the short input buffer. `launcher.service` now sends a
  zero-padded full-size path for both ordinary and domain filesystem IPC;
  offline tests assert the descriptor size. An integration run with the
  **flake-built patched emulator** then passed both account-session control
  calls and every deep account probe.

The default test also works on an unmodified emulator and explicitly lists
deep probes under `unexercised`; run `--deep-account --account-control` with
the flake-provided emulator to test those paths.
Account user-list wrappers, initial `acc:u0` acquisition/close and
`fsp-srv` initialization are covered by the default checks.

Measured on the provisioned OpenGL host: default Balatro and Gravity
Circuit runs took about **60–65 seconds**, and Arco v0/v1.1.0 about
**106/90 seconds**. Unlike
Balatro's 4–6 s readiness event, Arco v0's clean-title display event took
about 30 s; it is actual title initialization, not a blanket sleep. Common
remaining costs are emulator listener readiness (12–27 s), separate native
probes (9–14 s) and FTP's actual control/data round-trips (25–30 s).
The 128 KiB stress/rebind variants take longer by design. `verdict.json`
records exact stage and FTP timings. No fixed vanilla observation sleep
remains.

### Screenshot from the emulator

The synthetic LuaJIT rasterizer was retired. To update the README image,
run the **normal integration chain** with a private capture and visually
review its ignored screenshot first:

```sh
nix develop .#emulator -c python3 build/screenshot.py capture \
  --profile .emulator-local/profile.json --case balatro-update
# Inspect the reported private image and passed verdict. Only then:
nix develop -c python3 build/screenshot.py promote \
  .emulator-local/runs/<reviewed-run> --reviewed --replace
```

The capture is the emulator's own screenshot: the runner presses the
clone's screenshot hotkey and takes the guest framebuffer the emulator
saves, so there is no window chrome to crop and the X screen's size does not
matter. Promotion refuses an unpassed run, an image that is not a 16:9 guest
framebuffer, or a frame without the launcher's magenta status separator;
**review** it for private network addresses or any
unexpected copyrighted imagery before using `--reviewed`. This repository
ships only the resulting launcher UI screenshot, never profile data or
original game pixels.

The offline tests (`test/run.lua` and `python3 -m unittest discover -s test`)
run without an emulator or private inputs; exact-image gates still require
user-provided flat image dumps. Emulator tests are **opt-in** and never run
implicitly as part of `build/build.py`.
