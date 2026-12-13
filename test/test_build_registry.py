"""Synthetic-only checks of the common three-game, multi-edition archive contract."""
from __future__ import annotations

from pathlib import Path
import subprocess
import unittest

_ROOT = __import__("pathlib").Path(__file__).resolve().parents[1]
for _dir in (_ROOT, _ROOT / "build", _ROOT / "clients" / "python"):
    if str(_dir) not in __import__("sys").path:
        __import__("sys").path.insert(0, str(_dir))
import build
import games
import jksv_meta

ROOT = Path(__file__).resolve().parents[1]


class SharedArchiveContractTests(unittest.TestCase):
    def test_every_title_packs_identical_payload_bytes_and_fingerprint(self):
        images = []
        reference = {name: path.read_bytes() for name, path in
                     build.collect(games.get("balatro")).items()}
        for game in games.GAMES.values():
            files = build.collect(game)
            self.assertEqual({name: path.read_bytes() for name, path in files.items()},
                             reference)
            images.append(build.fingerprint(files))
        self.assertEqual(len({entry[:3] for entry in images}), 1)

    def test_metadata_distinguishes_titles_without_user_identity(self):
        for game in games.GAMES.values():
            with self.subTest(game=game.id):
                decoded = jksv_meta.decode(jksv_meta.encode(
                    app_id=game.app_id, save_size=game.save_size,
                    journal_size=game.journal_size))
                self.assertEqual(decoded["application_id"], f"{game.app_id:016x}")
                self.assertEqual(decoded["account_uid"], "00" * 16)
        self.assertEqual(len({game.app_id for game in games.GAMES.values()}), len(games.GAMES))

    def test_every_registered_title_has_a_matching_native_profile(self):
        proc = subprocess.run(["luajit", "-e", """
            package.path = 'src/lua/?.lua;' .. package.path
            for _, p in ipairs(require('launcher.offsets').profiles) do
                print(p.game .. '|' .. p.identity .. '|' .. string.format('%016x', p.app_id))
            end
        """], cwd=ROOT, capture_output=True, text=True, check=True)
        seen = set()
        for row in proc.stdout.splitlines():
            name, identity, app_id = row.split("|")
            self.assertIn(name, games.GAMES)
            game = games.get(name)
            self.assertEqual((identity, app_id), (game.identity, f"{game.app_id:016x}"))
            seen.add(name)
        self.assertEqual(seen, set(games.GAMES))


if __name__ == "__main__":
    unittest.main()
