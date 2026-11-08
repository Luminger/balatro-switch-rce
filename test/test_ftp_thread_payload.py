"""The generated ftp_thread experiment payload must stay in sync with source.

payloads/ftp_thread.lua embeds src/bl/ftp.lua and src/bl/ftp_server.lua
(the deployed save still runs the pre-DELE versions). Fails when the
generator was not re-run after editing either file.
"""
import pathlib
import shutil
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
PAYLOAD = ROOT / "payloads/ftp_thread.lua"


def extract(payload: str, marker: str) -> str:
    at = payload.index(marker) + len(marker)
    return payload[at:payload.index("]==]", at)]


class FtpThreadPayloadTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.payload = PAYLOAD.read_text()
        cls.worker = extract(cls.payload, "local WORKER=[==[")
        cls.embedded_ftp = extract(cls.payload, "local FTP_SRC=[==[")
        cls.embedded_server = extract(
            cls.payload, "local FTP_SERVER_SRC=[==[")

    def test_payload_exists_and_is_generated(self):
        self.assertIn("GENERATED FILE", self.payload)
        self.assertLess(len(self.payload), 512 * 1024)

    def test_embedded_ftp_matches_source(self):
        self.assertEqual(self.embedded_ftp,
                         (ROOT / "src/bl/ftp.lua").read_text(),
                         "payloads/ftp_thread.lua is stale: run "
                         "python3 tools/make_ftp_thread.py")
        self.assertEqual(self.embedded_server,
                         (ROOT / "src/bl/ftp_server.lua").read_text(),
                         "payloads/ftp_thread.lua is stale: run "
                         "python3 tools/make_ftp_thread.py")

    def test_worker_contract(self):
        # the worker needs direct fs access, must byte-gate both native
        # gadgets, and must clean up its mounts and listeners on stop
        self.assertIn("love.filesystem", self.worker)
        # the victim shim: love.graphics is DEFINED (pointing present at a
        # real C function) because the fs service chain passes
        # love.graphics.present as the hijack victim; its body never runs
        self.assertIn("love.graphics={present=love.filesystem.getInfo}",
                      self.worker)
        self.assertIn("tick gadget mismatch", self.worker)
        self.assertIn("sleep gadget mismatch", self.worker)
        self.assertIn('close_all("worker stop")', self.worker)
        self.assertIn("mount.fs.close()", self.worker)
        self.assertNotIn("filesystem.append", self.worker)
        # mounts use the Switch save-data taxonomy and raw account ids
        self.assertIn('prefix="save/account/"..uid', self.worker)

    @unittest.skipUnless(shutil.which("luajit"), "LuaJIT unavailable")
    def test_payload_and_worker_compile(self):
        for name, source in [("payload", self.payload),
                             ("worker", self.worker),
                             ("embedded-ftp", self.embedded_ftp),
                             ("embedded-server", self.embedded_server)]:
            with self.subTest(part=name), tempfile.TemporaryDirectory() as tmp:
                p = pathlib.Path(tmp) / "chunk.lua"
                p.write_text(source)
                run = subprocess.run(
                    ["luajit", "-b", str(p), "/dev/null"], cwd=ROOT,
                    capture_output=True, text=True, timeout=30)
                self.assertEqual(run.returncode, 0, run.stderr)


if __name__ == "__main__":
    unittest.main()
