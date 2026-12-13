"""Arco/Balatro 1.0.1f direct-frame oracle over private exact SDK images.

The native rp++ census established that these five SDK gadgets are the same
at the same RVAs. This test checks EACH consumed byte range, then replays
Lua's actual frame through SDK memcpy twice in Unicorn. The SDK executes;
no Python-side gadget finder or replacement target hook is involved. It
cannot establish that a native frame thread ran on the emulator or console.
"""
from __future__ import annotations

import hashlib
import os
from pathlib import Path
import subprocess
import unittest

ROOT = Path(__file__).resolve().parents[1]
SDK_BASE, FRAME_BASE, DATA_BASE = 0x40000000, 0x50000000, 0x700000000
SDK_TEXT = 0x5E78E0
X18 = 0x13579BDF2468ACE
FRAME_KEYS = {"frame_longjmp": 0x5C4534, "frame_load_table": 0x4BBC8,
              "frame_call4": 0x343DF8, "frame_save_result": 0x1922C0,
              "svc_exit_thread": 0x15F108}
# Offline independent instruction oracle, NOT shipped in the Lua registry.
FRAME_BYTES = {
    "frame_longjmp": "135040a9155841a9176042a9196843a91b7044a91d7845a9023440f95f0000910824476d0a2c486d0c34496d0e3c4a6d3f00007120149f1ac0031fd6",
    "frame_load_table": "a80240f90041348bf44f42a9f50b40f9fd7bc3a8c0035fd6",
    "frame_call4": "e00319aae10315aae20314aae30313aae7031faa083540f900013fd6f44f4ea9f6574da9f85f4ca9fa674ba9fd7b4aa9ffc30391c0035fd6",
    "frame_save_result": "600200f9f30b40f9fd7bc2a8c0035fd6",
    "svc_exit_thread": "410100d4c0035fd6",  # svc #0xa; ret
    "memcpy": "e80301cb0a0940925f0102eb62040054",
}
# Timer, barrier and raw-svc thread veneers Balatro f shares with Arco.
WORKER_BYTES = {
    "system_tick": "20e03bd5c0035fd6",
    "thread_sleep": "ac661214",
    "svc_wait": "810600d4c0035fd6",   # svc #0x34; ret
    "svc_signal": "a10600d4c0035fd6", # svc #0x35; ret
    "barrier": "bf3b03d5c0035fd6",
    "svc_start_thread": "210100d4c0035fd6",  # svc #9; ret
    "svc_exit_thread": "410100d4c0035fd6",   # svc #0xa; ret
    "svc_set_core_mask": "e10100d4c0035fd6", # svc #0xf; ret
}
WORKER_RVAS = {"system_tick": 0x12FC00, "thread_sleep": 0x12FD90,
               "svc_wait": 0x15F2D8, "svc_signal": 0x15F2E0,
               "barrier": 0x12B004, "svc_start_thread": 0x15F100,
               "svc_exit_thread": 0x15F108, "svc_set_core_mask": 0x15F158}

DRIVER = r'''
package.path = "src/lua/?.lua;" .. package.path
local frames = require("launcher.frames")
local profile = require("launcher.offsets").by_id("PROFILE_ID")
local off = profile.sdk
local sdk, base = 0x40000000, 0x50000000
local gadgets = {}
for _, key in ipairs(frames.GADGET_KEYS) do gadgets[key] = sdk + off[key] end
gadgets.call_target = off.frame_call_target
gadgets.memcpy = sdk + off.memcpy
local built = frames.build({base = base, gadgets = gadgets,
    calls = {{fn = gadgets.memcpy, args = {0x700002000, 0x700000000, 16, 0}},
             {fn = gadgets.memcpy, args = {0x700006000, 0x700004000, 16, 0}}}})
io.stderr:write(("size=%d results=%d,%d steps=%d\n"):format(
    built.size, built.result_offsets[1], built.result_offsets[2], built.steps))
io.write(frames.render(built))
'''

GATES = r'''
package.path = "src/lua/?.lua;" .. package.path
local profile = require("launcher.offsets").by_id("PROFILE_ID")
for _, key in ipairs({"frame_longjmp", "frame_load_table", "frame_call4",
                      "frame_save_result", "svc_exit_thread", "memcpy"}) do
    print(("%s|%x"):format(key, profile.sdk[key]))
end
print(("call_target|%x"):format(profile.sdk.frame_call_target))
'''


class _DirectFrame:
    profile_id: str
    flat_env: str
    sdk_sha: str
    main_sha: str
    memcpy_rva: int

    @classmethod
    def setUpClass(cls):
        root = Path(os.environ.get(cls.flat_env, ROOT / "dumps"))
        sdk_path, main_path = root / "sdk.flat.bin", root / "main.flat.bin"
        if not (sdk_path.is_file() and main_path.is_file()):
            raise unittest.SkipTest(f"private {cls.profile_id} flats unavailable")
        cls.sdk = sdk_path.read_bytes()
        if (hashlib.sha256(cls.sdk).hexdigest() != cls.sdk_sha
                or hashlib.sha256(main_path.read_bytes()).hexdigest() != cls.main_sha):
            raise AssertionError(f"provided {cls.profile_id} flats are not the pinned pair")
        try:
            import unicorn
            from unicorn import arm64_const
        except ImportError as exc:
            raise AssertionError("Unicorn is required to replay provided exact SDKs") from exc
        cls.ucmod, cls.arm = unicorn, arm64_const
        proc = subprocess.run(["luajit", "-e", GATES.replace("PROFILE_ID", cls.profile_id)],
                              cwd=ROOT, check=True, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, text=True, timeout=30)
        cls.gates = {}
        for row in proc.stdout.splitlines():
            key, *data = row.split("|")
            cls.gates[key] = data
        proc = subprocess.run(["luajit", "-e", DRIVER.replace("PROFILE_ID", cls.profile_id)],
                              cwd=ROOT, check=True, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, timeout=30)
        cls.frame = proc.stdout
        fields = proc.stderr.decode().strip().split()
        cls.size = int(fields[0].split("=")[1])
        cls.results = [int(x) for x in fields[1].split("=")[1].split(",")]
        if (len(cls.frame) != cls.size or int(fields[2].split("=")[1]) != 2
                or len(cls.results) != 2):
            raise AssertionError("Lua direct-frame constructor returned incomplete bytes")

    def test_exact_image_gates_cover_direct_call_epilogues(self):
        self.assertEqual(self.gates["call_target"], ["78"])
        lua_registry = (ROOT / "src/lua/launcher/offsets.lua").read_text()
        for key, rva in (*FRAME_KEYS.items(), ("memcpy", self.memcpy_rva)):
            with self.subTest(gadget=key):
                self.assertEqual(int(self.gates[key][0], 16), rva)
                code_hex = FRAME_BYTES[key]
                self.assertEqual(self.sdk[rva:rva + len(code_hex) // 2].hex(), code_hex)
                if key != "memcpy":  # SDK memcpy is the ONE image identity anchor.
                    self.assertNotIn(code_hex, lua_registry)
        # `call4` covers its whole blr/return epilogue in the offline oracle.
        self.assertEqual(len(FRAME_BYTES["frame_call4"]) // 2, 56)
        self.assertEqual(len(FRAME_BYTES["frame_longjmp"]) // 2, 60)

    def test_shared_worker_rvas_match_pinned_sdk(self):
        lua_registry = (ROOT / "src/lua/launcher/offsets.lua").read_text()
        for key, rva in WORKER_RVAS.items():
            with self.subTest(worker=key):
                self.assertRegex(lua_registry, rf"(?m)^\s*{key}\s*=\s*0x{rva:x},")
                expected = WORKER_BYTES[key]
                self.assertEqual(self.sdk[rva:rva + len(expected) // 2].hex(),
                                 expected)
                if key != "barrier":
                    self.assertNotIn(expected, lua_registry)

    def test_lua_frame_calls_real_sdk_memcpy_twice_with_full_pointer_results(self):
        ucmod, arm = self.ucmod, self.arm
        uc = ucmod.Uc(ucmod.UC_ARCH_ARM64, ucmod.UC_MODE_ARM)
        uc.mem_map(SDK_BASE, (SDK_TEXT + 0xFFF) & ~0xFFF, ucmod.UC_PROT_ALL)
        uc.mem_write(SDK_BASE, self.sdk[:SDK_TEXT])
        uc.mem_map(FRAME_BASE, (self.size + 0xFFF) & ~0xFFF, ucmod.UC_PROT_ALL)
        uc.mem_write(FRAME_BASE, self.frame)
        uc.mem_map(DATA_BASE, 0x10000, ucmod.UC_PROT_ALL)
        payloads = (b"0123456789ABCDEF", b"FEDCBA9876543210")
        for source, data in zip((DATA_BASE, DATA_BASE + 0x4000), payloads):
            uc.mem_write(source, data)
        uc.reg_write(arm.UC_ARM64_REG_X0, FRAME_BASE)
        uc.reg_write(arm.UC_ARM64_REG_X1, 0)
        uc.reg_write(arm.UC_ARM64_REG_X18, X18)
        uc.reg_write(arm.UC_ARM64_REG_SP, FRAME_BASE + self.size - 0x1000)
        memcpy = SDK_BASE + self.memcpy_rva
        # The frame terminates by returning into the svcExitThread veneer;
        # stop there, before the svc would trap in the kernel-less engine.
        end = SDK_BASE + FRAME_KEYS["svc_exit_thread"]
        observed, stopped = [], []

        def hook(engine, addr, size, _):
            if addr == memcpy:
                observed.append(tuple(engine.reg_read(reg) for reg in (
                    arm.UC_ARM64_REG_X0, arm.UC_ARM64_REG_X1,
                    arm.UC_ARM64_REG_X2, arm.UC_ARM64_REG_X3,
                    arm.UC_ARM64_REG_X18, arm.UC_ARM64_REG_SP)))
            elif addr == end:
                stopped.append(addr)
                engine.emu_stop()
            elif not (SDK_BASE <= addr < SDK_BASE + SDK_TEXT):
                raise AssertionError("frame jumped outside the pinned SDK text")

        uc.hook_add(ucmod.UC_HOOK_CODE, hook)
        uc.emu_start(SDK_BASE + FRAME_KEYS["frame_longjmp"], 0, count=1500)
        self.assertEqual(stopped, [end])
        self.assertEqual(len(observed), 2)
        for args, dest, source in zip(observed, (DATA_BASE + 0x2000, DATA_BASE + 0x6000),
                                      (DATA_BASE, DATA_BASE + 0x4000)):
            self.assertEqual(args[:4], (dest, source, 16, 0))
            self.assertEqual(args[4], X18)
            self.assertEqual(args[5] % 16, 0)
        for index, (dest, payload) in enumerate(zip(
                (DATA_BASE + 0x2000, DATA_BASE + 0x6000), payloads)):
            self.assertEqual(bytes(uc.mem_read(dest, 16)), payload)
            actual = int.from_bytes(uc.mem_read(FRAME_BASE + self.results[index], 8),
                                    "little")
            self.assertEqual(actual, dest)
            self.assertGreater(actual, 0xFFFFFFFF)
        self.assertEqual(uc.reg_read(arm.UC_ARM64_REG_X18), X18)


class BalatroFDirectFrameTests(_DirectFrame, unittest.TestCase):
    profile_id = "balatro-1.0.1f"
    flat_env = "LAUNCHER_FLAT_DIR"
    sdk_sha = "fb425c806154ad79d244a9b6022e5c10263706a128a1876feaa1c63998e6f2e4"
    main_sha = "8e3a5e6c1a37f7eee4f3ee9a85dbe4f5144689754c0707a0e592765716cb9674"
    memcpy_rva = 0x5947B0


class ArcoDirectFrameTests(_DirectFrame, unittest.TestCase):
    profile_id = "arco-v0+v1.2.0"
    flat_env = "LAUNCHER_ARCO_FLAT_DIR"
    sdk_sha = "a4be7b377d2db2a7addfe5be5901b187b31eea17f941e1cb66890c031733a2f1"
    main_sha = "75a710023a1ab851067741748bf9f66b270964c7a728e7c9b4a61d3b556d24a1"
    memcpy_rva = 0x5947C0


if __name__ == "__main__":
    unittest.main()
