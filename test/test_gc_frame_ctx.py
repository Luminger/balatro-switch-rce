"""Replay the ACTUAL Lua-built context frame through the exact GC SDK.

Private flat SDK image is required; no target bytes or title assets are in
this repository. The native C++ rp++ census found the instruction ranges;
Unicorn checks the constructed frame against their register/SP transitions.
Synthetic target hooks verify 4 GP arguments and return high-bit 64-bit x0.
This is an offline oracle, NOT a claim the thread has run on a console.
"""
from __future__ import annotations

import hashlib
import os
from pathlib import Path
import subprocess
import unittest

ROOT = Path(__file__).resolve().parents[1]
SDK_SHA = "325907645bd0abca0341a037f34196f3b6efe57894fa569463ea3b4dc05aae02"
SDK_TEXT = 0x5DC540
SDK_BASE = 0x40000000
FRAME_BASE = 0x50000000
TARGET_BASE = 0x60000000
ARGUMENTS = ((0x100000007, 5, 7, 9), (0x20000000B, 3, 6, 12))
SENTINEL_X18 = 0x13579BDF2468ACE
FLAT_ROOT = Path(os.environ.get("LAUNCHER_GC_JAPAN_FLAT_DIR",
                            ROOT / "dumps" / "gravity-circuit-japan"))

DRIVER = r'''
package.path = "src/lua/?.lua;" .. package.path
local M = require("launcher.frames_ctx")
local profile = require("launcher.offsets").by_id("gravity-circuit-japan-v1.0.8")
local off = profile.sdk
local sdk, base = 0x40000000, 0x50000000
local gadgets = {
    frame_longjmp = sdk + off.frame_longjmp,
    frame_ctx_loader = sdk + off.frame_ctx_loader,
    fiber_pop_gp = sdk + off.fiber_pop_gp,
    ctx_restore = sdk + off.ctx_restore,
    frame_ctx_partial = sdk + off.frame_ctx_partial,
    partial = sdk + off.frame_ctx_partial,
    frame_capture64 = sdk + off.frame_capture64,
    svc_exit_thread = sdk + off.svc_exit_thread,
}
local built = M.build({base = base, gadgets = gadgets,
    calls = {
        {fn = 0x60001000, args = {0x100000007, 5, 7, 9}},
        {fn = 0x60002000, args = {0x20000000b, 3, 6, 12}},
    }})
io.stderr:write(("size=%d results=%d,%d steps=%d\n"):format(
    built.size, built.result_offsets[1], built.result_offsets[2], built.steps))
io.write(M.render(built))
'''


class GCFrameContextReplayTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        sdk_path = FLAT_ROOT / "sdk.flat.bin"
        if not sdk_path.is_file():
            raise unittest.SkipTest("private GC flat SDK unavailable")
        cls.sdk = sdk_path.read_bytes()
        if hashlib.sha256(cls.sdk).hexdigest() != SDK_SHA:
            raise AssertionError("provided SDK is not the pinned Gravity Circuit image")
        try:
            import unicorn
            from unicorn import arm64_const
        except ImportError as exc:
            raise AssertionError("Unicorn is required to replay a provided exact GC image") from exc
        cls.unicorn, cls.arm = unicorn, arm64_const
        proc = subprocess.run(["luajit", "-e", DRIVER], cwd=ROOT, check=True,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=30)
        cls.frame = proc.stdout
        fields = proc.stderr.decode().strip().split()
        cls.size = int(fields[0].split("=")[1])
        cls.results = [int(x) for x in fields[1].split("=")[1].split(",")]
        cls.steps = int(fields[2].split("=")[1])
        if len(cls.frame) != cls.size or cls.steps != 2:
            raise AssertionError("Lua frame driver returned an incomplete construction")

        # A second construction calls the GC SDK's REAL memcpy twice, rather
        # than replacing a native target with an emulator-side hook. Pointers
        # sit above 32 bits so a truncated result is immediately visible.
        copy_driver = DRIVER.replace(
            '{fn = 0x60001000, args = {0x100000007, 5, 7, 9}}',
            '{fn = sdk + off.memcpy, args = {0x700002000, 0x700000000, 16, 0}}').replace(
            '{fn = 0x60002000, args = {0x20000000b, 3, 6, 12}}',
            '{fn = sdk + off.memcpy, args = {0x700006000, 0x700004000, 16, 0}}')
        if copy_driver.count('sdk + off.memcpy') != 2:
            raise AssertionError("memcpy frame did not use both exact-image targets")
        proc = subprocess.run(["luajit", "-e", copy_driver], cwd=ROOT, check=True,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=30)
        cls.copy_frame = proc.stdout
        cls.copy_results = [int(x) for x in proc.stderr.decode().strip()
                            .split()[1].split("=")[1].split(",")]
        if len(cls.copy_frame) != cls.size:
            raise AssertionError("memcpy frame has an unexpected size")

    def test_longjmp_two_calls_capture_full_width_without_touching_x18(self):
        ucmod, arm = self.unicorn, self.arm
        uc = ucmod.Uc(ucmod.UC_ARCH_ARM64, ucmod.UC_MODE_ARM)
        sdk_mapped = (SDK_TEXT + 0xFFF) & ~0xFFF
        uc.mem_map(SDK_BASE, sdk_mapped, ucmod.UC_PROT_ALL)
        uc.mem_write(SDK_BASE, self.sdk[:SDK_TEXT])
        frame_mapped = (self.size + 0xFFF) & ~0xFFF
        uc.mem_map(FRAME_BASE, frame_mapped, ucmod.UC_PROT_ALL)
        uc.mem_write(FRAME_BASE, self.frame)
        uc.mem_map(TARGET_BASE, 0x10000, ucmod.UC_PROT_ALL)
        uc.reg_write(arm.UC_ARM64_REG_X0, FRAME_BASE)
        uc.reg_write(arm.UC_ARM64_REG_X1, 0)
        uc.reg_write(arm.UC_ARM64_REG_X18, SENTINEL_X18)
        uc.reg_write(arm.UC_ARM64_REG_SP, FRAME_BASE + self.size - 0x1000)
        targets = {TARGET_BASE + 0x1000: ARGUMENTS[0],
                   TARGET_BASE + 0x2000: ARGUMENTS[1]}
        end = SDK_BASE + 0x158A20  # svcExitThread veneer, intercepted before svc
        visited, calls = [], []
        permitted = (
            (SDK_BASE + 0x5B5534, SDK_BASE + 0x5B5570),  # longjmp
            (SDK_BASE + 0x56F260, SDK_BASE + 0x56F270),  # next ctx pointer
            (SDK_BASE + 0x3BA524, SDK_BASE + 0x3BA540),  # pop x0..x7, ret
            (SDK_BASE + 0x567304, SDK_BASE + 0x56736C),  # partial ctx
            (SDK_BASE + 0x8FAD4, SDK_BASE + 0x8FAEC),    # 64-bit capture
        )

        def hook(engine, addr, size, _):
            visited.append(addr)
            if addr in targets:
                regs = [engine.reg_read(r) for r in (
                    arm.UC_ARM64_REG_X0, arm.UC_ARM64_REG_X1,
                    arm.UC_ARM64_REG_X2, arm.UC_ARM64_REG_X3)]
                sp = engine.reg_read(arm.UC_ARM64_REG_SP)
                x18 = engine.reg_read(arm.UC_ARM64_REG_X18)
                calls.append((addr, tuple(regs), sp, x18))
                engine.reg_write(arm.UC_ARM64_REG_X0, sum(regs) & ((1 << 64) - 1))
                engine.reg_write(arm.UC_ARM64_REG_PC,
                                 engine.reg_read(arm.UC_ARM64_REG_X30))
            elif addr == end:
                engine.emu_stop()
            elif not any(lo <= addr <= hi for lo, hi in permitted):
                raise AssertionError(f"frame reached an undeclared instruction at {addr:#x}")

        uc.hook_add(ucmod.UC_HOOK_CODE, hook)
        uc.emu_start(SDK_BASE + 0x5B5534, 0, count=500)
        self.assertEqual(len(calls), 2, "oracle never saw both callable targets")
        self.assertEqual([addr for addr, _, _, _ in calls], list(targets))
        for addr, args, sp, x18 in calls:
            self.assertEqual(args, targets[addr])
            self.assertEqual(sp % 16, 0)
            self.assertEqual(x18, SENTINEL_X18)
        self.assertEqual(visited[-1], end)
        self.assertEqual(uc.reg_read(arm.UC_ARM64_REG_X18), SENTINEL_X18)
        for index, result_offset in enumerate(self.results):
            actual = int.from_bytes(uc.mem_read(FRAME_BASE + result_offset, 8), "little")
            self.assertEqual(actual, sum(ARGUMENTS[index]))
            self.assertGreater(actual, 0xFFFFFFFF, "capture was truncated to 32 bits")

    def test_real_sdk_memcpy_roundtrips_two_high_pointers(self):
        ucmod, arm = self.unicorn, self.arm
        uc = ucmod.Uc(ucmod.UC_ARCH_ARM64, ucmod.UC_MODE_ARM)
        uc.mem_map(SDK_BASE, (SDK_TEXT + 0xFFF) & ~0xFFF, ucmod.UC_PROT_ALL)
        uc.mem_write(SDK_BASE, self.sdk[:SDK_TEXT])
        uc.mem_map(FRAME_BASE, (self.size + 0xFFF) & ~0xFFF, ucmod.UC_PROT_ALL)
        uc.mem_write(FRAME_BASE, self.copy_frame)
        source1, dest1 = 0x700000000, 0x700002000
        source2, dest2 = 0x700004000, 0x700006000
        src1, src2 = b"0123456789ABCDEF", b"FEDCBA9876543210"
        uc.mem_map(source1, 0x10000, ucmod.UC_PROT_ALL)
        uc.mem_write(source1, src1)
        uc.mem_write(source2, src2)
        uc.reg_write(arm.UC_ARM64_REG_X0, FRAME_BASE)
        uc.reg_write(arm.UC_ARM64_REG_X1, 0)
        uc.reg_write(arm.UC_ARM64_REG_X18, SENTINEL_X18)
        uc.reg_write(arm.UC_ARM64_REG_SP, FRAME_BASE + self.size - 0x1000)
        memcpy = SDK_BASE + 0x589198
        end = SDK_BASE + 0x158A20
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
                raise AssertionError("native frame left the exact SDK code mapping")

        uc.hook_add(ucmod.UC_HOOK_CODE, hook)
        uc.emu_start(SDK_BASE + 0x5B5534, 0, count=1500)
        self.assertEqual(stopped, [end])
        self.assertEqual(len(observed), 2, "native memcpy oracle did not run twice")
        for args, dest, src in zip(observed, (dest1, dest2), (source1, source2)):
            self.assertEqual(args[:4], (dest, src, 16, 0))
            self.assertEqual(args[4], SENTINEL_X18)
            self.assertEqual(args[5] % 16, 0)
        self.assertEqual(bytes(uc.mem_read(dest1, 16)), src1)
        self.assertEqual(bytes(uc.mem_read(dest2, 16)), src2)
        for off, dest in zip(self.copy_results, (dest1, dest2)):
            self.assertEqual(int.from_bytes(uc.mem_read(FRAME_BASE + off, 8), "little"),
                             dest)
            self.assertGreater(dest, 0xFFFFFFFF)
        self.assertEqual(uc.reg_read(arm.UC_ARM64_REG_X18), SENTINEL_X18)


if __name__ == "__main__":
    unittest.main()
