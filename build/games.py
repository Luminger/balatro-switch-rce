"""Supported-title registry.

Every title runs the SAME launcher payload: one tree under `src/lua/`, one
fingerprint, with the running image identified once at boot by its main and
SDK identity anchors (see `src/lua/launcher/offsets.lua` and `resolve.lua`); an
unrecognized image is unsupported. So an entry here states
only what cannot be shared, which is everything the console and JKSV impose:

  * `app_id`, `save_size`, `journal_size` - written into the JKSV metadata,
    read from `ns_applet.NS_ApplicationControlData`.
  * `identity` - the save-identity directory the title itself sets, which is
    the prefix inside the archive. The native image is selected by code,
    never by a save label; build.py cross-checks the archive prefix against
    the profiles that claim this game (see `check_identity`).
  * `jksv_folder` and `display_name` - what the operator types and sees.

To add a title: add an entry here, and add a profile to
`src/lua/launcher/offsets.lua` naming its `present`/`got_memcpy` RVAs and the
SDK offsets for the image. No per-game Lua, no vendored tree, no fork.
"""
from __future__ import annotations

from dataclasses import dataclass, field
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

# The shared payload. These are deliberately not per-game knobs: a title
# that needed different launcher sources would be a fork, which is what this
# registry exists to avoid.
SRC = ROOT / "src" / "lua"
# The entry points a LÖVE title loads first. Both are shipped to every
# title: main.lua shadows the game's own and is where the launcher starts
# (or hands over to the game); conf.lua only runs the game's conf.lua, and
# is shipped so that it replaces the one earlier builds put there.
TOP_LEVEL = (("conf.lua", "conf.lua"), ("main.lua", "main.lua"))
# (subdir-relative-to-SRC, suffixes to include). Assets are part of the
# identity: see TRACKED in launcher/fingerprint.lua, which must enumerate
# exactly these suffixes for the build cross-check to agree.
COLLECT = (("launcher", (".lua",)), ("launcher/assets", (".ttf",)))
# Shipped but not fingerprinted: the font license must accompany the bundled
# subset, but it is not code and stays out of the identity.
LICENSE_FILES = {"launcher/assets/OFL.txt": SRC / "launcher" / "assets" / "OFL.txt"}


@dataclass(frozen=True)
class Game:
    id: str
    display_name: str
    jksv_folder: str            # name of the folder under JKSV/ on the SD card
    identity: str               # love.filesystem save identity, prefix inside the zip
    app_id: int                 # Nintendo application id (titleID)
    save_size: int              # bytes, from applet control data
    journal_size: int           # bytes, from applet control data
    # Everything below is the shared payload, identical for every title.
    src: Path = SRC
    top_level: tuple[tuple[str, str], ...] = TOP_LEVEL
    collect: tuple[tuple[str, tuple[str, ...]], ...] = COLLECT
    license_files: dict[str, Path] = field(default_factory=lambda: dict(LICENSE_FILES))
    fingerprint: bool = True    # cross-check the FNV-1a identity against fingerprint.lua
    tests: bool = True          # run test/run.lua and test/test_*.py before packing


GAMES: dict[str, Game] = {
    "balatro": Game(
        id="balatro",
        display_name="Balatro",
        jksv_folder="Balatro",
        identity=".lovegame",
        app_id=0x0100CD801CE5E000,
        save_size=16 * 1024 * 1024,
        journal_size=16 * 1024 * 1024,
    ),
    "gravity-circuit": Game(
        id="gravity-circuit",
        display_name="Gravity Circuit",
        jksv_folder="Gravity Circuit",
        identity=".Gravity Circuit",
        app_id=0x01008D9019128000,
        save_size=16 * 1024 * 1024,
        journal_size=16 * 1024 * 1024,
    ),
    # The Japanese Oizumi Amuzio release is a distinct application and save
    # format, despite sharing the game's save identity and its SDK code.
    # Its physical cartridge supplied the exact 1.0.8 image verified here;
    # Japanese digital releases must still match that image to use its profile.
    "gravity-circuit-japan": Game(
        id="gravity-circuit-japan",
        display_name="Gravity Circuit (Japan)",
        jksv_folder="Gravity Circuit",
        identity=".Gravity Circuit",
        app_id=0x010030F01AF7E000,
        save_size=4 * 1024 * 1024,
        journal_size=1 * 1024 * 1024,
    ),
    "arco": Game(
        id="arco",
        display_name="Arco",
        jksv_folder="Arco",
        identity=".arco",
        app_id=0x0100E6601ACB6000,
        save_size=4 * 1024 * 1024,
        journal_size=1 * 1024 * 1024,
    ),
}


def get(name: str) -> Game:
    try:
        return GAMES[name]
    except KeyError as e:
        raise SystemExit(
            f"unknown --game {name!r}; choose from: {', '.join(sorted(GAMES))}"
        ) from e
