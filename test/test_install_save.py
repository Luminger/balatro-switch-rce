"""The installer's host-side decisions, especially the ones that protect a save.

The console side is exercised on hardware; what is testable here is every
rule that decides WHETHER to write and WHERE: archive validation, the
compatibility gate's inputs, slot selection, and the refusal to touch the
account the launcher is running as.
"""
import io
import sys
import unittest
import zipfile
from pathlib import Path

_ROOT = __import__("pathlib").Path(__file__).resolve().parents[1]
for _dir in (_ROOT, _ROOT / "build", _ROOT / "clients" / "python"):
    if str(_dir) not in __import__("sys").path:
        __import__("sys").path.insert(0, str(_dir))

import games as game_registry
import install_save
import jksv_meta

BALATRO = game_registry.GAMES["balatro"]


def archive_bytes(*, app_id: int = BALATRO.app_id, identity: str = ".lovegame",
                  files: dict[str, bytes] | None = None, meta: bool = True,
                  extra: list[str] | None = None) -> bytes:
    files = files if files is not None else {"conf.lua": b"return 1\n"}
    buffer = io.BytesIO()
    with zipfile.ZipFile(buffer, "w") as dst:
        if meta:
            dst.writestr(install_save.META,
                         jksv_meta.encode(app_id=app_id, save_size=BALATRO.save_size,
                                          journal_size=BALATRO.journal_size))
        for name, data in files.items():
            dst.writestr(f"{identity}/{name}", data)
        for name in extra or []:
            dst.writestr(name, b"x")
    return buffer.getvalue()


class ArchiveReading(unittest.TestCase):
    def write(self, data: bytes) -> Path:
        path = Path(self.enterContext(__import__("tempfile").TemporaryDirectory()))
        target = path / "a.zip"
        target.write_bytes(data)
        return target

    def test_reads_identity_app_id_and_files(self):
        archive = install_save.read_archive(self.write(archive_bytes(
            files={"conf.lua": b"a", "launcher/app.lua": b"bb"})))
        self.assertEqual(archive.app_id, BALATRO.app_id)
        self.assertEqual(archive.identity, ".lovegame")
        self.assertEqual(archive.files,
                         {"/.lovegame/conf.lua": b"a", "/.lovegame/launcher/app.lua": b"bb"})
        self.assertEqual(archive.total, 3)
        self.assertIn("Balatro", archive.game)

    def test_paths_are_absolute_save_paths(self):
        archive = install_save.read_archive(self.write(archive_bytes()))
        for path in archive.files:
            self.assertTrue(path.startswith("/.lovegame/"), path)

    def test_refuses_without_jksv_metadata(self):
        with self.assertRaises(SystemExit) as caught:
            install_save.read_archive(self.write(archive_bytes(meta=False)))
        self.assertIn("not a JKSV save archive", str(caught.exception))

    def test_refuses_two_identity_directories(self):
        data = archive_bytes(extra=[".other/main.lua"])
        with self.assertRaises(SystemExit) as caught:
            install_save.read_archive(self.write(data))
        self.assertIn("one save-identity directory", str(caught.exception))

    def test_refuses_a_path_that_escapes_the_save(self):
        buffer = io.BytesIO()
        with zipfile.ZipFile(buffer, "w") as dst:
            dst.writestr(install_save.META,
                         jksv_meta.encode(app_id=BALATRO.app_id,
                                          save_size=BALATRO.save_size,
                                          journal_size=BALATRO.journal_size))
            dst.writestr(".lovegame/../../etc/passwd", b"x")
        with self.assertRaises(SystemExit) as caught:
            install_save.read_archive(self.write(buffer.getvalue()))
        self.assertIn("escapes the save", str(caught.exception))

    def test_refuses_metadata_without_files(self):
        with self.assertRaises(SystemExit) as caught:
            install_save.read_archive(self.write(archive_bytes(files={})))
        self.assertIn("no files", str(caught.exception))

    def test_reports_the_declared_application_id_of_another_game(self):
        # The gate itself lives in main(), comparing this against the console.
        gravity = game_registry.GAMES["gravity-circuit"]
        archive = install_save.read_archive(self.write(
            archive_bytes(app_id=gravity.app_id)))
        self.assertEqual(archive.app_id, gravity.app_id)
        self.assertNotEqual(archive.app_id, BALATRO.app_id)


class Batching(unittest.TestCase):
    def test_splits_a_file_larger_than_the_chunk(self):
        batches = install_save.plan_batches({"/a": b"x" * 2500}, chunk=1000, limit=10_000)
        jobs = [job for batch in batches for job in batch]
        self.assertEqual([(j.offset, len(j.data)) for j in jobs],
                         [(0, 1000), (1000, 1000), (2000, 500)])
        self.assertTrue(all(j.total == 2500 for j in jobs))

    def test_groups_small_files_up_to_the_limit(self):
        files = {f"/f{i}": b"y" * 400 for i in range(10)}
        batches = install_save.plan_batches(files, chunk=1000, limit=1000)
        self.assertTrue(all(sum(len(j.data) for j in b) <= 1000 for b in batches))
        self.assertEqual(sum(len(b) for b in batches), 10)

    def test_every_byte_is_covered_exactly_once(self):
        files = {"/a": bytes(range(256)) * 5, "/b": b"z" * 3, "/c": b""}
        batches = install_save.plan_batches(files, chunk=100, limit=250)
        rebuilt: dict[str, bytearray] = {}
        for batch in batches:
            for job in batch:
                buf = rebuilt.setdefault(job.path, bytearray(job.total))
                buf[job.offset:job.offset + len(job.data)] = job.data
        self.assertEqual({k: bytes(v) for k, v in rebuilt.items()}, files)

    def test_an_empty_file_still_gets_a_job(self):
        batches = install_save.plan_batches({"/empty": b""}, chunk=100, limit=100)
        jobs = [job for batch in batches for job in batch]
        self.assertEqual(len(jobs), 1)
        self.assertEqual((jobs[0].offset, jobs[0].total, jobs[0].data), (0, 0, b""))


class SlotSelection(unittest.TestCase):
    def records(self) -> list[dict]:
        return [
            dict(uid="aa" * 16, nickname="Sample", running=False, total=100, free=90),
            dict(uid="bb" * 16, nickname="Alias", running=True, total=None, free=None),
            dict(uid="cc" * 16, nickname="Sample 2", running=False, total=100, free=50),
        ]

    def test_selects_by_nickname(self):
        self.assertEqual(install_save.choose_slot(self.records(), "Sample 2")["uid"],
                         "cc" * 16)

    def test_selects_by_uid_prefix(self):
        self.assertEqual(install_save.choose_slot(self.records(), "cccc")["nickname"],
                         "Sample 2")

    def test_nickname_match_is_case_insensitive_and_exact(self):
        self.assertEqual(install_save.choose_slot(self.records(), "sample")["nickname"],
                         "Sample")

    def test_refuses_the_running_account_by_name(self):
        with self.assertRaises(SystemExit) as caught:
            install_save.choose_slot(self.records(), "Alias")
        message = str(caught.exception)
        self.assertIn("running as", message)
        self.assertIn("cannot be written", message)

    def test_refuses_the_running_account_by_uid(self):
        with self.assertRaises(SystemExit) as caught:
            install_save.choose_slot(self.records(), "bb" * 16)
        self.assertIn("running as", str(caught.exception))

    def test_the_running_account_is_never_a_candidate(self):
        # Even a uid prefix shared with the running account must not select it.
        records = self.records()
        records[1]["uid"] = "aa" * 16          # same prefix as a selectable slot
        chosen = install_save.choose_slot(records, "aa")
        self.assertFalse(chosen["running"])
        self.assertEqual(chosen["nickname"], "Sample")

    def test_refuses_an_unknown_slot_and_lists_candidates(self):
        with self.assertRaises(SystemExit) as caught:
            install_save.choose_slot(self.records(), "Nobody")
        message = str(caught.exception)
        self.assertIn("no selectable slot", message)
        self.assertIn("Sample 2", message)

    def test_refuses_an_ambiguous_prefix(self):
        records = [dict(uid="dd01", nickname="A", running=False, total=1, free=1),
                   dict(uid="dd02", nickname="B", running=False, total=1, free=1),
                   dict(uid="ee", nickname="R", running=True, total=None, free=None)]
        with self.assertRaises(SystemExit) as caught:
            install_save.choose_slot(records, "dd")
        self.assertIn("more than one slot", str(caught.exception))


class ArgumentRules(unittest.TestCase):
    def test_listing_needs_neither_archive_nor_slot(self):
        self.assertIsNone(install_save.argument_problem(
            archive=None, slot=None, listing=True))

    def test_listing_still_accepts_an_archive(self):
        self.assertIsNone(install_save.argument_problem(
            archive=Path("a.zip"), slot=None, listing=True))

    def test_installing_needs_an_archive(self):
        problem = install_save.argument_problem(
            archive=None, slot="Sample 2", listing=False)
        self.assertIn("archive is required", str(problem))

    def test_installing_needs_a_slot(self):
        problem = install_save.argument_problem(
            archive=Path("a.zip"), slot=None, listing=False)
        self.assertIn("--slot is required", str(problem))

    def test_a_complete_install_invocation_is_accepted(self):
        self.assertIsNone(install_save.argument_problem(
            archive=Path("a.zip"), slot="Sample 2", listing=False))


class ConsoleChunks(unittest.TestCase):
    def test_base64_literal_needs_no_escaping(self):
        literal = install_save.lua_string(bytes(range(256)))
        self.assertTrue(literal.startswith("[==[") and literal.endswith("]==]"))
        self.assertNotIn("]==]", literal[4:-4])

    def test_staged_modules_exist_and_are_ordered_after_dependencies(self):
        for name in install_save.STAGED:
            self.assertTrue((install_save.HERE / "src" / "lua" / "launcher" / f"{name}.lua").exists(),
                            f"{name}.lua is staged but missing")
        self.assertLess(install_save.STAGED.index("service"),
                        install_save.STAGED.index("accounts"))
        self.assertLess(install_save.STAGED.index("accounts"),
                        install_save.STAGED.index("save_install"))


if __name__ == "__main__":
    unittest.main()
