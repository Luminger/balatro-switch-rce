"""The generated rpc_thread experiment payload must stay in sync with source.

payloads/rpc_thread.lua embeds src/bl/rpc.lua (the deployed save still runs
the pre-framing module, so the payload carries its own copy). This test
fails when the generator was not re-run after editing rpc.lua, and
syntax-checks the payload plus its embedded worker program.
"""
import pathlib
import shutil
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
PAYLOAD = ROOT / "payloads/rpc_thread.lua"
STAGE1 = ROOT / "payloads/rpc_thread_stage1.lua"
RPC_SRC = ROOT / "src/bl/rpc.lua"
JSON_SRC = ROOT / "src/bl/json.lua"


def extract(payload: str, marker: str) -> str:
    at = payload.index(marker) + len(marker)
    return payload[at:payload.index("]==]", at)]


class RpcThreadPayloadTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.payload = PAYLOAD.read_text()
        cls.worker = extract(cls.payload, "local WORKER=[==[")
        cls.embedded_rpc = extract(cls.payload, "local RPC_SRC=[==[")

    def test_payload_exists_and_is_generated(self):
        self.assertIn("GENERATED FILE", self.payload)
        self.assertLess(len(self.payload), 32768,
                        "payload exceeds the 32 KiB main-RPC request cap")

    def test_stage1_embeds_current_json_codec(self):
        stage1 = STAGE1.read_text()
        self.assertIn("GENERATED FILE", stage1)
        self.assertLess(len(stage1), 32768)
        at = stage1.index("_G.__BL_EXP_JSON=[==[") + len("_G.__BL_EXP_JSON=[==[")
        embedded = stage1[at:stage1.index("]==]", at)]
        self.assertEqual(embedded, JSON_SRC.read_text(),
                         "rpc_thread_stage1.lua is stale: run "
                         "python3 tools/make_rpc_thread.py")

    def test_embedded_rpc_matches_source(self):
        self.assertEqual(self.embedded_rpc, RPC_SRC.read_text(),
                         "payloads/rpc_thread.lua is stale: run "
                         "python3 tools/make_rpc_thread.py")

    def test_worker_safety_contract(self):
        self.assertNotIn("filesystem.append", self.worker)
        self.assertNotIn(".append(", self.worker)
        self.assertNotIn("filesystem.write", self.worker)
        self.assertIn("tick gadget mismatch", self.worker)
        self.assertIn("adapter.initialized=true", self.worker)
        # The worker must not need love.graphics (it has none).
        self.assertNotIn("love.graphics", self.worker)

    @unittest.skipUnless(shutil.which("luajit"), "LuaJIT unavailable")
    def test_payload_and_worker_compile(self):
        for name, source in [("payload", self.payload),
                             ("worker", self.worker),
                             ("embedded-rpc", self.embedded_rpc)]:
            with self.subTest(part=name), tempfile.TemporaryDirectory() as tmp:
                p = pathlib.Path(tmp) / "chunk.lua"
                p.write_text(source)
                run = subprocess.run(
                    ["luajit", "-b", str(p), "/dev/null"], cwd=ROOT,
                    capture_output=True, text=True, timeout=30)
                self.assertEqual(run.returncode, 0, run.stderr)


if __name__ == "__main__":
    unittest.main()
