"""The launcher API reference is generated and must not drift."""
from __future__ import annotations

from pathlib import Path
import subprocess
import sys
import unittest

ROOT = Path(__file__).resolve().parents[1]


class ApiDocsTests(unittest.TestCase):
    def test_launcher_api_doc_is_up_to_date(self):
        proc = subprocess.run([sys.executable, "tools/gen_api_docs.py", "--check"],
                              cwd=ROOT, capture_output=True, text=True)
        self.assertEqual(proc.returncode, 0,
                         proc.stdout + proc.stderr +
                         "\nrun tools/gen_api_docs.py to regenerate")

    def test_doc_documents_the_save_log_switch(self):
        doc = (ROOT / "docs" / "LAUNCHER-API.md").read_text()
        self.assertIn("log.set_file_logging", doc)
        self.assertIn("love.ffi.declare", doc)
        self.assertIn("launcher.payload.context", doc)


if __name__ == "__main__":
    unittest.main()
