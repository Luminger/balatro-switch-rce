#!/usr/bin/env python3
"""Build a launcher savegame archive for a JKSV restore.

The supported games are declared in `games.py` (`--game` selects one;
default `balatro` preserves the historical behaviour). Each entry declares
its save identity, Nintendo application id and which source files ship.

For Balatro the install flow is:

    .lovegame/conf.lua          shadows the cart's conf.lua -> requires launcher.app
    .lovegame/main.lua          shadows the cart's main.lua -> Balatro skipped
    .lovegame/launcher/*.lua          guarded native-call layer (no automatic SDK calls)

That works because love.filesystem resolves savedata ahead of the romfs game
source, which was proven on hardware:

    require(savedata)=SHADOWED-FROM-SAVEDATA  path=?.lua;?/init.lua
    read-precedence: savedata WINS romfs

Every title ships the SAME payload; see games.py. Gravity Circuit
(`--game gravity-circuit`) and Arco (`--game arco`) differ from Balatro
only in their JKSV metadata and save-identity directory, so a converged
tree reports one fingerprint for all of them.

JKSV metadata is generated from the documented packed struct, with a zero
account UID. No exported ZIP, personal profile or game .jkr files are
needed. JKSV WIPES the existing save on restore; game progress is
intentionally not retained by this launcher.

Usage:
  build.py -o work/love2d-balatro.zip
  build.py --game gravity-circuit -o work/GC-new.zip
"""
from __future__ import annotations

import argparse
import games as game_registry
import jksv_meta
import shutil
import subprocess
import sys
import zipfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
META = ".nx_save_meta.bin"


def luajit() -> str | None:
    return shutil.which("luajit")


def syntax_check(files: list[Path]) -> None:
    lj = luajit()
    if not lj:
        print("warn: luajit not on PATH, skipping syntax checks", file=sys.stderr)
        return
    # Bundled assets are shipped verbatim; only Lua is parsed.
    files = [f for f in files if f.suffix == ".lua"]
    for f in files:
        p = subprocess.run([lj, "-bl", str(f), "/dev/null"], capture_output=True, text=True)
        if p.returncode != 0:
            raise SystemExit(f"syntax error in {f}:\n{p.stderr.strip()}")
    print(f"  syntax ok: {len(files)} lua files")


def run_tests() -> None:
    lj = luajit()
    if lj:
        p = subprocess.run([lj, "test/run.lua"], cwd=HERE, capture_output=True, text=True)
        tail = (p.stdout or "").strip().splitlines()[-1:] or ["(no output)"]
        print(f"  tests: {tail[0]}")
        if p.returncode != 0:
            raise SystemExit("tests failed; refusing to build\n" + p.stdout)
    p = subprocess.run([sys.executable, "-m", "unittest", "discover", "-s", "test", "-p", "test_*.py"],
                       cwd=HERE, capture_output=True, text=True)
    if p.returncode != 0:
        raise SystemExit("metadata tests failed; refusing to build\n" + p.stdout + p.stderr)
    print("  metadata tests: passed")


FNV_PRIME, FNV_OFFSET = 16777619, 2166136261


def fnv1a(h: int, data: bytes) -> int:
    for b in data:
        h ^= b
        h = (h * FNV_PRIME) & 0xFFFFFFFF
    return h


def fingerprint(files: dict[str, Path]) -> tuple[str, int, int, list[tuple[str, str, int]]]:
    """The same FNV-1a over "path\\0contents" that src/launcher/fingerprint.lua computes.

    Implicit by construction: derived from the bytes themselves, so nothing
    needs bumping, nothing depends on git, and the value printed here is the
    value the console will log.
    """
    h, total, manifest = FNV_OFFSET, 0, []
    for rel in sorted(files):
        # Must mirror TRACKED in src/launcher/fingerprint.lua exactly, or the runtime
        # fingerprint and this one silently disagree.
        if not rel.endswith((".lua", ".ttf")):
            continue
        data = files[rel].read_bytes()
        h = fnv1a(fnv1a(fnv1a(h, rel.encode()), b"\0"), data)
        total += len(data)
        manifest.append((rel, f"{fnv1a(fnv1a(FNV_OFFSET, rel.encode()), data):08x}", len(data)))
    return f"{h:08x}", len(manifest), total, manifest


def annotation_gate() -> None:
    """Refuse a build that adds an untyped function declaration.

    The launcher sources are migrating to LuaLS contracts, and the explicit
    debt in tools/lua_untyped_baseline.json is what remains. This gate does
    not require the migration to be finished; it requires it not to go
    backwards, which is the only property a build can enforce cheaply. The
    type check itself is tools/check_typed_lua.sh, which needs the language
    server and is run on demand rather than per build.
    """
    script = HERE / "tools" / "lua_annotation_inventory.py"
    if not script.is_file():
        return
    out = subprocess.run([sys.executable, str(script), "--enforce-new"],
                         cwd=HERE, capture_output=True, text=True)
    if out.returncode != 0:
        print(out.stdout.strip())
        raise SystemExit("new untyped Lua declarations; annotate them or "
                         "update the baseline deliberately")
    print("  no new untyped Lua declarations")


def check_identity(game: game_registry.Game) -> None:
    """Require the launcher's profiles to agree with games.py on the title.

    One payload now serves every supported title, and the launcher uses the
    save identity as independent evidence that the code signature selected
    the right game (see resolve.identity_conflict). That evidence is only
    worth anything while the two declarations agree, and they live in
    different languages, so the agreement is checked every build rather than
    maintained by hand. A game with no profile of its own yet is not an
    error; a profile that contradicts games.py is.
    """
    lj = luajit()
    if not lj:
        return
    registry_path = game.src / "launcher" / "offsets.lua"
    if not registry_path.exists():
        # A tree that predates the shared launcher carries its own offsets;
        # there is nothing here to agree with yet.
        print(f"  note: {game.id} ships no launcher/offsets.lua; identity not cross-checked")
        return
    src_dir = game.src.relative_to(HERE).as_posix()
    driver = f"""
package.path = "{src_dir}/?.lua;" .. package.path
local registry = require("launcher.offsets")
for _, profile in ipairs(registry.profiles) do
    if profile.game == "{game.id}" then
        io.write(profile.id, "\\t", tostring(profile.identity), "\\t",
                 string.format("%016x", profile.app_id or 0), "\\n")
    end
end
"""
    out = subprocess.run([lj, "-"], input=driver, capture_output=True, text=True)
    if out.returncode != 0:
        raise SystemExit(f"identity cross-check failed to run: {out.stderr.strip()}")
    rows = [line.split("\t") for line in out.stdout.splitlines() if line.strip()]
    for profile_id, identity, app_id in rows:
        if identity != game.identity:
            raise SystemExit(
                f"profile {profile_id} declares identity {identity!r} but games.py "
                f"says {game.identity!r}; the launcher's cross-game check relies "
                "on these agreeing")
        if app_id != f"{game.app_id:016x}":
            raise SystemExit(
                f"profile {profile_id} declares app id {app_id} but games.py says "
                f"{game.app_id:016x}; the per-account save survey names saves by "
                "this id, so a wrong one would ask about another title")
    if rows:
        print(f"  identity and app id cross-checked against {len(rows)} "
              f"profile(s): {game.identity}")
    else:
        print(f"  note: no launcher profile declares game {game.id!r} yet")


def crosscheck(game: game_registry.Game, files: dict[str, Path], expect: str) -> None:
    """Run fingerprint.lua over the same files and require the same answer.

    Two implementations of one hash drift silently, and the failure mode is a
    log that misidentifies its own build - so it is verified every build. The
    driver reads the files from disk rather than embedding them, because
    embedding Lua sources inside a Lua literal is both huge and ambiguous
    ("[[[" starts a long string, not a table key).
    """
    lj = luajit()
    if not lj:
        return
    rels = sorted(r for r in files if r.endswith((".lua", ".ttf")))
    listing = ", ".join('"%s"' % r for r in rels)
    src_dir = game.src.relative_to(HERE).as_posix()
    driver = f"""
package.path = "{src_dir}/?.lua;" .. package.path
local paths = {{{listing}}}
local function slurp(p)
    local fh = io.open("{src_dir}/" .. p, "rb")
    if not fh then return nil end
    local d = fh:read("*a"); fh:close(); return d
end
local function known(p)
    for _, q in ipairs(paths) do if q == p then return true end end
    return false
end
love = {{ filesystem = {{
    getDirectoryItems = function(dir)
        local out = {{}}
        for _, p in ipairs(paths) do
            local d, name = p:match("^(.*)/([^/]+)$")
            if (d or "") == dir then out[#out + 1] = name or p end
        end
        table.sort(out)
        return out
    end,
    getInfo = function(p) return known(p) and {{ size = 0 }} or nil end,
    read = slurp,
}} }}
local id = require("launcher.fingerprint").compute()
io.write(id)
"""
    proc = subprocess.run([lj, "-e", driver], capture_output=True, text=True, cwd=HERE)
    got = (proc.stdout or "").strip()
    if proc.returncode != 0 or got != expect:
        raise SystemExit(
            f"fingerprint mismatch: python={expect} lua={got!r}\n{proc.stderr.strip()}")
    print(f"  fingerprint cross-checked against fingerprint.lua: {expect}")


def collect(game: game_registry.Game) -> dict[str, Path]:
    """savedata-relative path -> source file, per the game's manifest."""
    out: dict[str, Path] = {}
    for dest_rel, src_rel in game.top_level:
        out[dest_rel] = game.src / src_rel
    for sub, suffixes in game.collect:
        for suffix in suffixes:
            for f in sorted((game.src / sub).glob(f"*{suffix}")):
                out[f"{sub}/{f.name}"] = f
    return out


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--game", default="balatro", choices=sorted(game_registry.GAMES),
                    help="which launcher to pack (default: balatro)")
    ap.add_argument("-o", "--out", required=True, type=Path)
    args = ap.parse_args()

    game = game_registry.get(args.game)
    files = collect(game)

    bid, nfiles, nbytes, manifest = fingerprint(files)
    print(f"== build {game.display_name} {bid} ({nfiles} tracked files, {nbytes}B)")
    for rel, fh, size in manifest:
        print(f"     {fh[:6]}  {size:6d}  {rel}")

    print("== validate")
    syntax_check(sorted(set(files.values())))
    annotation_gate()
    check_identity(game)
    if game.fingerprint:
        crosscheck(game, files, bid)
    if game.tests:
        run_tests()

    print("== pack")
    metadata = jksv_meta.encode(app_id=game.app_id, save_size=game.save_size,
                                journal_size=game.journal_size)
    decoded = jksv_meta.decode(metadata)
    if decoded["application_id"] != f"{game.app_id:016x}" or decoded["account_uid"] != "00" * 16:
        raise SystemExit("JKSV metadata identity/privacy self-check failed")
    entries = {META, *(f"{game.identity}/{n}" for n in files),
               *(f"{game.identity}/{n}" for n in game.license_files)}
    args.out.parent.mkdir(parents=True, exist_ok=True)
    man = args.out.with_suffix(".manifest.txt")
    if args.out.exists() or man.exists():
        raise SystemExit(f"refusing to overwrite {args.out} or {man}; use a new name")
    with args.out.open("xb") as output:
        with zipfile.ZipFile(output, "w", zipfile.ZIP_DEFLATED) as dst:
            dst.writestr(META, metadata)
            for rel, path in files.items():
                dst.writestr(f"{game.identity}/{rel}", path.read_bytes())
            for rel, path in game.license_files.items():
                dst.writestr(f"{game.identity}/{rel}", path.read_bytes())
    with zipfile.ZipFile(args.out) as check:
        if set(check.namelist()) != entries or len(check.namelist()) != len(entries):
            raise SystemExit("packed archive has an unexpected or duplicate member")
        if check.read(META) != metadata:
            raise SystemExit("packed archive modified generated metadata")
        if any(check.read(f"{game.identity}/{rel}") != path.read_bytes()
               for rel, path in files.items()):
            raise SystemExit("packed launcher differs from tested source")
        if any(check.read(f"{game.identity}/{rel}") != path.read_bytes()
               for rel, path in game.license_files.items()):
            raise SystemExit("packed license file differs from source")

    # The manifest lands next to the zip, so a pulled log's per-file hashes
    # can be matched against the exact tree that produced it.
    man.write_text(f"build {game.display_name} {bid}  {nfiles} files  {nbytes}B\n" +
                   "".join(f"{fh}  {size:7d}  {rel}\n" for rel, fh, size in manifest))
    print(f"  manifest -> {man}")

    print(f"  {args.out}: {args.out.stat().st_size}B - standalone ({game.display_name} skipped)")
    print(f"  generated JKSV {len(metadata)}-byte metadata; NO game saves/account UID")
    print(f"  WARNING: JKSV restore wipes {game.display_name} progress (standalone launcher only)")
    for rel, path in files.items():
        print(f"    + {game.identity}/{rel} ({path.stat().st_size}B)")
    for rel, path in game.license_files.items():
        print(f"    + {game.identity}/{rel} ({path.stat().st_size}B)")
    print(f"  next: copy the zip to the console's JKSV/{game.jksv_folder}/ folder and restore it")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
