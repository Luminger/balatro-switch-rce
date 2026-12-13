# Agent orientation

One shared launcher payload serves every supported title (Balatro, Gravity
Circuit, Gravity Circuit Japan, Arco). Per-image differences live only in two
registries:
`src/lua/launcher/offsets.lua` (runtime profiles) and `build/games.py` (build/JKSV
metadata). The running image is identified once at boot from its main and
SDK identity anchors; an unrecognised image is unsupported and stops at
resolution.

## The API available to payloads and over RPC

**[docs/LAUNCHER-API.md](docs/LAUNCHER-API.md)** is the reference for
everything a payload or an RPC `eval` can call — logging (including turning
save writes off), the native-call surface, and the payload `ctx`. It is
**generated** from the sources:

```sh
python3 build/gen_api_docs.py          # regenerate after changing the surface
python3 build/gen_api_docs.py --check  # fail if it is stale
```

Add a public symbol to the `MANIFEST` in `build/gen_api_docs.py` to document
it; it must carry its `@param`/`@return` contract.

The RPC **wire** protocol (methods, framing, error codes, `host`/`worker`/
`main` eval targets) is [docs/rpc-protocol.md](docs/rpc-protocol.md). The
emulator integration harness is [docs/EMULATOR-TESTS.md](docs/EMULATOR-TESTS.md).

## Time

Launcher code never calls `os.time()`, `os.clock()` or a bare `os.date()`:
libc's clock differs per title. Uptime comes from `launcher.log` (`uptime()`,
on `love.timer`), wall time from one SDK reading (`launcher.wallclock`, a
profile offset), and `launcher.stdtime` replaces Lua's own clock functions
with ones built on those. `test/timekeeping.lua` enforces this.

## What every Lua state is given

`launcher.setup` runs once in main (at boot) and in every worker (when it
takes its config): the clock functions above, `require` of a missing module
as an error instead of an abort, and no `love.event.quit` (it crashes the
title on hardware; the title is closed from the HOME menu). Put anything
else that must hold in every state there, not in one program.

## Layout

- `src/lua/` - the launcher payload that ships in the save (`launcher.*`).
- `src/rust/` - `loverce`, the command-line client, and `loverce-proto`.
- `build/` - Python: the archive builder, its registry, the gates, the API
  doc generator and the emulator harness. Python is build and tooling only.
- `clients/python/loverce_rpc.py` - the scripting client (`LauncherClient`).
- `test/protocol_vectors.json` - what both clients must produce.

## Gates (run before claiming anything passes)

```sh
nix develop -c luajit test/run.lua                    # production Lua suite
nix develop -c env LAUNCHER_TEST_ORDER=reverse luajit test/run.lua
nix develop -c python3 build/lua_annotation_inventory.py --require-complete
nix develop -c sh build/check_typed_lua.sh            # LuaLS types
nix develop -c python3 -m unittest discover -s test -p 'test_*.py'
nix develop .#rust -c sh -c 'cd src/rust && cargo fmt --check && cargo test \
    && cargo-clippy clippy --all-targets -- -D warnings'
```

Invoke clippy as `cargo-clippy clippy`: a `cargo clippy` finds a rustup
proxy in `~/.cargo/bin` first, if there is one, and builds with a different
compiler.

Every live Lua function must carry a `@param`/`@return` contract; the build
refuses otherwise. Exact-image and emulator tests need user-provisioned
private inputs under the ignored `.emulator-local/`; they skip without them.

## Do not commit

Title content, keys, firmware, save material or raw emulator state. `.gitignore`
covers `.emulator-local/` and the NSP/XCI/NCA/key/save formats.
