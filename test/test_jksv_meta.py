"""Offline schema/privacy tests; no console or previous backup ZIP required."""
import pathlib
import sys
import unittest

_ROOT = __import__("pathlib").Path(__file__).resolve().parents[1]
for _dir in (_ROOT, _ROOT / "build", _ROOT / "clients" / "python"):
    if str(_dir) not in __import__("sys").path:
        __import__("sys").path.insert(0, str(_dir))
import games as game_registry
import jksv_meta


class MetadataTests(unittest.TestCase):
    def test_fixed_revision_and_privacy(self):
        balatro = game_registry.get("balatro")
        data = jksv_meta.encode(timestamp=123456789, app_id=balatro.app_id,
                                save_size=balatro.save_size,
                                journal_size=balatro.journal_size)
        self.assertEqual(len(data), 86)
        self.assertEqual(data[:5], b"JKSV\x01")
        self.assertEqual(data[13:29], bytes(16))
        parsed = jksv_meta.decode(data)
        self.assertEqual(parsed["account_uid"], "00" * 16)
        self.assertEqual(parsed["application_id"], "0100cd801ce5e000")
        self.assertEqual(parsed["data_size"], 16 * 1024 * 1024)
        self.assertEqual(parsed["journal_size"], 16 * 1024 * 1024)
        self.assertEqual(parsed["save_type"], 1)
        self.assertEqual(parsed["space_id"], 1)
        self.assertEqual(parsed["commit_id"], 0)

    def test_rejects_corruption(self):
        balatro = game_registry.get("balatro")
        valid = jksv_meta.encode(timestamp=123, app_id=balatro.app_id,
                                 save_size=balatro.save_size,
                                 journal_size=balatro.journal_size)
        with self.assertRaises(ValueError):
            jksv_meta.decode(valid[:-1])
        with self.assertRaises(ValueError):
            jksv_meta.decode(b"BAD!" + valid[4:])

    def test_identity_cannot_be_defaulted(self):
        # A default app id would silently stamp one title's metadata onto
        # another title's archive, which JKSV would happily restore.
        with self.assertRaises(TypeError):
            jksv_meta.encode(timestamp=1)
        with self.assertRaises(TypeError):
            jksv_meta.encode(timestamp=1, app_id=0x0100CD801CE5E000)

    def test_every_registered_game_round_trips(self):
        for name, game in sorted(game_registry.GAMES.items()):
            with self.subTest(game=name):
                data = jksv_meta.encode(
                    timestamp=1,
                    app_id=game.app_id,
                    save_size=game.save_size,
                    journal_size=game.journal_size,
                )
                parsed = jksv_meta.decode(data)
                self.assertEqual(parsed["application_id"], f"{game.app_id:016x}")
                self.assertEqual(parsed["data_size"], game.save_size)
                self.assertEqual(parsed["journal_size"], game.journal_size)
                self.assertEqual(parsed["account_uid"], "00" * 16)


if __name__ == "__main__":
    unittest.main()
