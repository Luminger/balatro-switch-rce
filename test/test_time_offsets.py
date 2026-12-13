"""Exact-image check of the SDK clock offsets every profile declares.

launcher.wallclock calls nn::time::IsInitialized and
nn::time::StandardUserSystemClock::GetCurrentTime at profile RVAs. Both are
exported, so a private flat SDK dump names them: the RVAs in offsets.lua
must be exactly where those symbols are. Skips without private dumps.
"""
from __future__ import annotations

import importlib.util
import os
from pathlib import Path
import shutil
import subprocess
import unittest

ROOT = Path(__file__).resolve().parents[1]
SYMBOLS = {
    "time_initialized": "_ZN2nn4time13IsInitializedEv",
    "time_now": "_ZN2nn4time23StandardUserSystemClock14GetCurrentTimeEPNS0_9PosixTimeE",
}
# Which private dump directory holds an SDK of which title.
FLAT_DIRS = {
    "LAUNCHER_FLAT_DIR": "balatro",
    "LAUNCHER_ARCO_FLAT_DIR": "arco",
    "LAUNCHER_GC_JAPAN_FLAT_DIR": "gravity-circuit-japan",
}
DUMP = """
package.path = "src/lua/?.lua;" .. package.path
for _, profile in ipairs(require("launcher.offsets").profiles) do
    print(profile.game, profile.id, profile.sdk.time_initialized, profile.sdk.time_now)
end
"""


def declared() -> dict[str, set[tuple[int, int]]]:
    """Per game, the (time_initialized, time_now) pairs its profiles declare."""
    out = subprocess.run(["luajit", "-e", DUMP], cwd=ROOT, check=True,
                         capture_output=True, text=True).stdout
    pairs: dict[str, set[tuple[int, int]]] = {}
    for line in out.splitlines():
        game, _profile, initialized, now = line.split("\t")
        pairs.setdefault(game, set()).add((int(initialized), int(now)))
    return pairs


@unittest.skipUnless(shutil.which("luajit"), "luajit unavailable")
class TimeOffsetTests(unittest.TestCase):
    def test_every_profile_declares_both_offsets(self):
        pairs = declared()
        self.assertEqual(set(pairs), {"balatro", "gravity-circuit",
                                      "gravity-circuit-japan", "arco"})
        for game, declared_pairs in pairs.items():
            for initialized, now in declared_pairs:
                self.assertGreater(initialized, 0, game)
                self.assertGreater(now, initialized, game)

    def test_declared_offsets_are_the_exported_sdk_symbols(self):
        spec = importlib.util.spec_from_file_location("nso_syms", ROOT / "build" / "nso_syms.py")
        assert spec and spec.loader
        tool = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(tool)
        pairs = declared()
        checked = 0
        for variable, game in FLAT_DIRS.items():
            folder = os.environ.get(variable)
            sdk_path = Path(folder) / "sdk.flat.bin" if folder else None
            if not (sdk_path and sdk_path.is_file()):
                continue
            with self.subTest(game=game):
                sdk = sdk_path.read_bytes()
                dyn = tool.dynamic(sdk, tool.mod0(sdk)["dynamic"])
                exports = {symbol["name"]: symbol["value"]
                           for symbol in tool.symbols(sdk, dyn) if symbol["defined"]}
                found = (exports[SYMBOLS["time_initialized"]], exports[SYMBOLS["time_now"]])
                self.assertIn(found, pairs[game])
                checked += 1
        if not checked:
            self.skipTest("no private SDK flat dump provided")


if __name__ == "__main__":
    unittest.main()
