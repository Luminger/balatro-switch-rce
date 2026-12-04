"""The FS ZIP binder targets only the selected Account save."""
from __future__ import annotations

import importlib.util
from pathlib import Path
import struct
import tempfile
import unittest
from zipfile import ZipFile

import jksv_meta


SCRIPT = Path(__file__).resolve().parents[1] / "tools" / "prepare_fs_save.py"
SPEC = importlib.util.spec_from_file_location("prepare_fs_save", SCRIPT)
assert SPEC and SPEC.loader
PREP = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(PREP)


class PrivateSaveTests(unittest.TestCase):
    def test_selected_uid_and_virtual_save_path(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            generic, backup = root / "generic.zip", root / "backup.zip"
            uid = bytes(range(1, 17))
            meta = bytearray(jksv_meta.encode(timestamp=1))
            meta[13:29] = uid
            with ZipFile(generic, "w") as out:
                out.writestr(PREP.META, jksv_meta.encode(timestamp=1))
                out.writestr(".lovegame/main.lua", "return true\n")
            with ZipFile(backup, "w") as out:
                out.writestr(PREP.META, meta)
                out.writestr("large-game-file", b"X" * (2 * 1024 * 1024))

            self.assertEqual(PREP.selected_uid(backup), uid)
            files = PREP.members(generic)
            files[PREP.CONFIG] = uid.hex().encode() + b"\n"
            self.assertIn(".lovegame/bl_fs_user.hex", files)
            self.assertNotIn("bl_fs_user.hex", files)
            self.assertNotIn("bl_fs_auto", files)

    def test_zero_uid_is_not_an_account_identity(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            backup = Path(tmp) / "backup.zip"
            with ZipFile(backup, "w") as out:
                out.writestr(PREP.META, jksv_meta.encode(timestamp=1))
            with self.assertRaisesRegex(ValueError, "not the selected Balatro"):
                PREP.selected_uid(backup)


if __name__ == "__main__":
    unittest.main()
