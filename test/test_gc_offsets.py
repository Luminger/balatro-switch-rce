"""Exact-image gates for Western and cartridge-derived Japanese GC NSOs."""
from __future__ import annotations

import hashlib
import importlib.util
import os
import pathlib
import re
import struct
import unittest

HERE = pathlib.Path(__file__).resolve().parents[1]
FLAT_ROOT = pathlib.Path(os.environ.get(
    "LAUNCHER_GC_FLAT_DIR", HERE / "dumps" / "gravity-circuit"))
JAPAN_ROOT = pathlib.Path(os.environ.get(
    "LAUNCHER_GC_JAPAN_FLAT_DIR", HERE / "dumps" / "gravity-circuit-japan"))

IMAGES = {
    "base": {
        "profile": "gravity-circuit-v1.0",
        "main_sha256": "97b27e267917ee52bbd038fb45c7b76740ef1efb2b5165ad0aaf1d902ca88ed0",
        "sdk_sha256": "325907645bd0abca0341a037f34196f3b6efe57894fa569463ea3b4dc05aae02",
        "present": 0x239360,
        "got_memcpy": 0x51A6E8,
        "got_addend": 0x366530,
        "present_head": "fd7bbea9f44f01a9fd030091081700d0",
    },
    "update": {
        "profile": "gravity-circuit-v1.2.1",
        "main_sha256": "36f0751a9b0b67f29ac761006e4a6bbf4f318069333fc5a5a85afb378deec98d",
        "sdk_sha256": "325907645bd0abca0341a037f34196f3b6efe57894fa569463ea3b4dc05aae02",
        "present": 0x289C40,
        "got_memcpy": 0x54D9E0,
        "got_addend": 0x386730,
        "present_head": "fd7bbea9f44f01a9fd030091481600d0",
    },
}

ESHOP_BASE_TAIL = "eb54f7979ab60494"

JAPAN_IMAGE = {
    "profile": "gravity-circuit-japan-v1.0.8",
    "main_sha256": "a10bbdb72af631e610022ef12786d4fc848378e9c6636b11b76e3b7d204798b0",
    "sdk_sha256": IMAGES["base"]["sdk_sha256"],
    "present": 0x239370,
    "present_head": IMAGES["base"]["present_head"],
    "present_tail_offset": 0x64,
    "present_tail": "e754f7979ab60494",
    "got_memcpy": 0x51A6E8,
    "got_addend": 0x366540,
    "app_id": 0x010030F01AF7E000,
    "save_size": 4 * 1024 * 1024,
    "journal_size": 1 * 1024 * 1024,
}

# The exported SDK symbols are independently checked at every function RVA
# declared by GRAVITY_CIRCUIT_SDK. Veneer entries are valid exports too: their
# symbol value is the callable entry, even when its first instruction branches.
SDK_EXPORTS = {
    "nifm_init": (0x398DE0, "_ZN2nn4nifm10InitializeEv"),
    "nifm_submit_now": (0x399EE0, "_ZN2nn4nifm20SubmitNetworkRequestEv"),
    "nifm_ip": (0x399B40, "_ZN2nn4nifm26GetCurrentPrimaryIpAddressEPNS_6socket6InAddrE"),
    "sock_init": (0x1413C0, "_ZN2nn6socket10InitializeEPvmmi"),
    "socket": (0x140F50, "_ZN2nn6socket6SocketEiii"),
    "bind": (0x140E40, "_ZN2nn6socket4BindEiPK8sockaddrj"),
    "listen": (0x140ED0, "_ZN2nn6socket6ListenEii"),
    "accept": (0x140E20, "_ZN2nn6socket6AcceptEiP8sockaddrPj"),
    "recv": (0x140DA0, "_ZN2nn6socket4RecvEiPvmi"),
    "send": (0x140DE0, "_ZN2nn6socket4SendEiPKvmi"),
    "close": (0x140FA0, "_ZN2nn6socket5CloseEi"),
    "setsockopt": (0x140EF0, "_ZN2nn6socket10SetSockOptEiiiPKvj"),
    "poll": (0x140FD0, "_ZN2nn6socket4PollEPNS0_6PollFdEmi"),
    "fcntl": (0x141090, "_ZN2nn6socket5FcntlEiiz"),
    "sock_error": (0x1412C0, "_ZN2nn6socket12GetLastErrnoEv"),
    "system_tick": (0x128660, "_ZN2nn2os13GetSystemTickEv"),
    "thread_sleep": (0x128520, "_ZN2nn2os11SleepThreadENS_8TimeSpanE"),
    "save_find": (0xD9340, "_ZN2nn2fs6detail22FindSaveDataWithFilterEPNS0_12SaveDataInfoENS0_15SaveDataSpaceIdERKNS0_14SaveDataFilterE"),
    "save_commit": (0x9BD20, "_ZN2nn2fs6detail18FileSystemAccessor6CommitEv"),
    "account_user_count": (0x192CB0, "_ZN2nn7account12GetUserCountEPi"),
    "time_initialized": (0x3DD990, "_ZN2nn4time13IsInitializedEv"),
    "time_now": (0x3E0650, "_ZN2nn4time23StandardUserSystemClock14GetCurrentTimeEPNS0_9PosixTimeE"),
    "account_list_users": (0x192D40, "_ZN2nn7account12ListAllUsersEPiPNS0_3UidEi"),
    "svc_get_service": (0x140700, "_ZN2nn2sm16GetServiceHandleEPNS_3svc6HandleEPKcm"),
    "svc_send_sync": (0x13F2B0, "_ZN2nn2sf4hipc15SendSyncRequestENS_3svc6HandleEPvm"),
    "light_event_init": (0x123800, "_ZN2nn2os20InitializeLightEventEPNS0_14LightEventTypeEbNS0_14EventClearModeE"),
    "light_event_signal": (0x123840, "_ZN2nn2os16SignalLightEventEPNS0_14LightEventTypeE"),
    "light_event_wait": (0x1239D0, "_ZN2nn2os14WaitLightEventEPNS0_14LightEventTypeE"),
    "light_event_clear": (0x1239A0, "_ZN2nn2os15ClearLightEventEPNS0_14LightEventTypeE"),
    "light_event_finalize": (0x123830, "_ZN2nn2os18FinalizeLightEventEPNS0_14LightEventTypeE"),
    "auto_sleep_getter": (0x1ACB00, "_ZN2nn2am17GetSelfControllerEv"),
    "frame_longjmp": (0x5B5534, "longjmp"),
}
FS_WRAPPERS = {
    0xA28F0: "_ZN2nn2fs6detail8RegisterEONSt3__110unique_ptrINS1_18FileSystemAccessorENS2_14default_deleteIS4_EEEE",
    0xA2920: "_ZN2nn2fs6detail4FindEPPNS1_18FileSystemAccessorEPKc",
    0xA2950: "_ZN2nn2fs6detail10UnregisterEPKc",
}
FS_MOUNT_METHODS = {
    0xCEA688: "_ZN2nn2fs6detail10MountTable5MountEONSt3__110unique_ptrINS1_18FileSystemAccessorENS3_14default_deleteIS5_EEEE",
    0xCEA690: "_ZN2nn2fs6detail10MountTable4FindEPPNS1_18FileSystemAccessorEPKc",
    0xCEA698: "_ZN2nn2fs6detail10MountTable7UnmountEPKc",
}

SDK_GADGETS = {
    "memcpy": (0x589198, "e80301cb090940923f0102eb22040054"),
    "thunk_ptr": (0x8962C, "000c40f902078052080040f9040d40f90301805280001fd6"),
    "launder": (0x75500, "fd7bbea9f30b00f9fd030091a00100b4011c40f9f30300aa410100b4682640f9080100b4602a40f900013fd6e0031f2a7f1e00f9f30b40f9fd7bc2a8c0035fd6"),
    "fiber_switch": (0x12EE80, "ffc303d1020080d2e24f00a9f45701a9f65f02a9f86703a9fa6f04a9fc7705a9fe0b06a9e8a703adeaaf04adecb705adeebf06ade2030091020000f9220040f95f000091e04f40a9f45741a9f65f42a9f86743a9fa6f44a9fc7745a9fe3340f9e8a743adeaaf44adecb745adeebf46adffc30391c0035fd6"),
    "fiber_pop_gp": (0x3BA524, "e00740a9e20f41a9e41742a9e61f43a9fd7b44a9ff4301911f2003d5c0035fd6"),
    "fiber_capture": (0x31D6C, "c0023fd6600a00f9f44f42a9f65741a9fd7bc3a8c0035fd6"),
    "ctx_restore": (0x5672E4, "020c41a9041442a9061c43a9082444a90a2c45a90c3446a90e3c47a9124c49a914544aa9165c4ba918644ca91a6c4da91c744ea91e8040f90004516d020c526d0414536d061c546d0824556d0a2c566d0c34576d0e3c586d1044596d124c5a6d14545b6d165c5c6d18645d6d1a6c5e6d1c745f6d1e0041fd1f0441fd107c40f9000440a91f020091c0035fd6"),
    "ctx_save": (0x567370, "000400a9020c01a9041402a9061c03a9082404a90a2c05a90c3406a90e3c07a9104408a9124c09a914540aa9165c0ba918640ca91a6c0da91c740ea91e7800f9e1030091017c00f91e8000f90004116d"),
    "fp_capture": (0x563658, "081940f900013fd6e0031f2a600200fdf44f42a9f50b40f9fd7bc3a8c0035fd6"),
    "system_tick": (0x128660, "20e03bd5c0035fd6"),
    "thread_sleep": (0x128520, "3c621214"),
    "save_find": (0xD9340, "ffc302d1fd7b08a9fd030291f54b00f9f44f0aa9e00200b4a8630091f40302aaf503012af30300aa"),
    "save_commit": (0x9BD20, "fd7bbda9f65701a9fd030091f44f02a914400191f30300aae00314aa05821494e00313aa41008052"),
    "account_user_count": (0x192CB0, "fd7bbea9f30b00f9fd030091f30300aaa8c71094080040f9a1730091081140f9"),
    "account_list_users": (0x192D40, "ff0303d1fd7b09a9fd430291f55300f9f44f0ba9f503022af40301aaf30300aa"),
    "svc_get_service": (0x140700, "fd7bbea9f44f01a9fd030091f30300aa420100b4280040395f0400f1"),
    "svc_send_sync": (0x13F2B0, "fd7bbfa9fd030091e80302aa027c409269d03bd53f0101eba0000054"),
    "svc_close_handle": (0x158AB8, "c10200d4c0035fd6"),
    "svc_wait": (0x158BF0, "810600d4c0035fd6"),
    "svc_signal": (0x158BF8, "a10600d4c0035fd6"),
    "light_event_init": (0x123800, "280080525f04007108040039e8179f1a3f000072080000394800805208119f1a"),
    "light_event_signal": (0x123840, "ff0301d1fd7b01a9fd430091f65702a9f44f03a9f30300aa684640384803003454008052"),
    "light_event_wait": (0x1239D0, "ff0301d1fd7b01a9fd430091f65702a9f44f03a9f30300aa684640388804003435008052"),
    "light_event_clear": (0x1239A0, "08100091bf3903d509fd5f883f090071a10000541ffd0988"),
    "light_event_finalize": (0x123830, "1f040039c0035fd6"),
    "auto_sleep_getter": (0x1ACB00, "fd7bbea9f30b00f9fd030091685a00d008b145f913f941f9330100b4680240f9e00313aa080140f9"),
    "svc_create_thread": (0x158A00, "e00f1ff8010100d4e20340f9410000b9ff430091c0035fd6"),
    "svc_start_thread": (0x158A18, "210100d4c0035fd6"),
    "svc_exit_thread": (0x158A20, "410100d4c0035fd6"),
    "svc_get_priority": (0x158A30, "e00f1ff8810100d4e20340f9410000b9ff430091c0035fd6"),
    "svc_get_core_mask": (0x158A50, "e007bfa9c10100d4e30340f9610000b9e30740f9620000f9ff430091c0035fd6"),
    "svc_set_core_mask": (0x158A70, "e10100d4c0035fd6"),
    "svc_wait_sync": (0x158AC8, "e00f1ff8010300d4e20340f9410000b9ff430091c0035fd6"),
    "frame_longjmp": (0x5B5534, "135040a9155841a9176042a9196843a91b7044a91d7845a9023440f95f0000910824476d0a2c486d0c34496d0e3c4a6de00301aa410000b5200080d2c0031fd6"),
    "frame_load_table": (0x4ADEC, "a80240f90041348bf44f42a9f50b40f9fd7bc3a8c0035fd6"),
    "frame_ctx_loader": (0x56F260, "e00313aae10315aaf44f41a9fe57c2a8c0035fd6"),
    "frame_ctx_partial": (0x567304, "14544aa9"),
    "frame_capture64": (0x8FAD4, "a0023fd6600200f920008052f44f42a9f65741a9fd7bc3a8c0035fd6"),
    "frame_save_result": (0x18B8B0, "600200f9f30b40f9fd7bc2a8c0035fd6"),
}
SDK_LAYOUT = {"mod0": 0x8, "launder_arg1": 0x38,
              "launder_callee": 0x48, "launder_arg0": 0x50,
              "barrier": 0x1239BC,
              "save_mount_head": 0xCFF8F8}
GC_CALL_CANDIDATE = (
    0x342EB8,
    "280340f9083540f9e4030091a52301d1e6430091e00319aae10315aae20314aa"
    "e30313aae7031faa00013fd6087c40921f000071e003889af44f4ea9007c4092"
    "f6574da9f85f4ca9fa674ba9fd7b4aa9ffc30391c0035fd6",
)


def load_symbol_tool():
    spec = importlib.util.spec_from_file_location("nso_syms", HERE / "build" / "nso_syms.py")
    module = importlib.util.module_from_spec(spec)
    assert spec and spec.loader
    spec.loader.exec_module(module)
    return module


class GravityCircuitImageTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.symbol_tool = load_symbol_tool()
        cls.offsets_lua = (HERE / "src/lua/launcher/offsets.lua").read_text()
        cls.profile_blocks = {}
        for profile in (entry["profile"] for entry in IMAGES.values()):
            tail = cls.offsets_lua.split(f'id = "{profile}"', 1)[1]
            cls.profile_blocks[profile] = tail.split("\n    },", 1)[0]
        cls.sdk_block = cls.offsets_lua.split(
            "local GRAVITY_CIRCUIT_SDK = {", 1)[1].split("\n}", 1)[0]

    def read_image_pair(self, version):
        folder = FLAT_ROOT / version
        main_path, sdk_path = folder / "main.flat.bin", folder / "sdk.flat.bin"
        if not main_path.is_file() or not sdk_path.is_file():
            self.skipTest(f"Gravity Circuit {version} flat dumps unavailable")
        main, sdk = main_path.read_bytes(), sdk_path.read_bytes()
        expected = IMAGES[version]
        self.assertEqual(hashlib.sha256(main).hexdigest(), expected["main_sha256"])
        self.assertEqual(hashlib.sha256(sdk).hexdigest(), expected["sdk_sha256"])
        return main, sdk, expected

    def test_base_and_update_sdk_images_are_identical(self):
        _, base_sdk, _ = self.read_image_pair("base")
        _, update_sdk, _ = self.read_image_pair("update")
        self.assertEqual(base_sdk, update_sdk)

    def test_main_profiles_and_memcpy_import_relocations(self):
        for version, expected in IMAGES.items():
            with self.subTest(version=version):
                main, _, _ = self.read_image_pair(version)
                profile = self.profile_blocks[expected["profile"]]
                for key in ("present", "mod0", "got_memcpy"):
                    value = expected["present"] if key == "present" else 0x8 if key == "mod0" else expected["got_memcpy"]
                    self.assertRegex(profile, rf"(?m)^\s*{key}\s*=\s*0x{value:x},")
                self.assertIn(f'present_head = "{expected["present_head"]}"', profile)
                self.assertEqual(main[expected["present"]:expected["present"] + 16].hex(),
                                 expected["present_head"])
                if version == "base":
                    self.assertIn("present_tail_offset = 0x64", profile)
                    self.assertIn(f'present_tail = "{ESHOP_BASE_TAIL}"', profile)
                    self.assertEqual(main[expected["present"] + 0x64:
                                          expected["present"] + 0x6C].hex(), ESHOP_BASE_TAIL)
                self.assertEqual(struct.unpack_from("<Q", main, expected["got_memcpy"])[0],
                                 expected["got_addend"])
                info = self.symbol_tool.mod0(main)
                self.assertEqual(info["mod0"], 0x8)
                dyn = self.symbol_tool.dynamic(main, info["dynamic"])
                symbols = self.symbol_tool.symbols(main, dyn)
                imports = self.symbol_tool.got_slots(main, dyn, symbols)
                self.assertEqual(imports.get(expected["got_memcpy"]), "memcpy")

    def test_sdk_exports_and_all_declared_gadget_rvas(self):
        _, sdk, _ = self.read_image_pair("base")
        info = self.symbol_tool.mod0(sdk)
        self.assertEqual(info["mod0"], 0x8)
        for name, value in SDK_LAYOUT.items():
            self.assertRegex(self.sdk_block, rf"(?m)^\s*{name}\s*=\s*0x{value:x},")
        dyn = self.symbol_tool.dynamic(sdk, info["dynamic"])
        exports = {symbol["value"]: symbol["name"]
                   for symbol in self.symbol_tool.symbols(sdk, dyn)
                   if symbol["defined"]}
        for field, (rva, symbol_name) in SDK_EXPORTS.items():
            with self.subTest(rva=hex(rva)):
                self.assertRegex(self.sdk_block,
                                 rf"(?m)^\s*{field}\s*=\s*0x{rva:x},")
                self.assertEqual(exports.get(rva), symbol_name)
        for name, (rva, signature) in SDK_GADGETS.items():
            with self.subTest(gadget=name):
                self.assertRegex(self.sdk_block, rf"(?m)^\s*{name}\s*=\s*0x{rva:x},")
                # Expected opcodes live only in this offline oracle; the
                # shipped registry carries RVAs and two identity anchors.
                self.assertEqual(sdk[rva:rva + len(bytes.fromhex(signature))].hex(), signature)
        for profile in self.profile_blocks.values():
            self.assertIn("sdk = GRAVITY_CIRCUIT_SDK,", profile)
            self.assertNotIn("signatures =", profile)

    def test_context_restore_loads_the_declared_register_state(self):
        _, sdk, _ = self.read_image_pair("base")
        off = SDK_GADGETS["ctx_restore"][0]
        gp, fp, sp_src, lr_src = set(), set(), None, None
        for i in range(0, len(bytes.fromhex(SDK_GADGETS["ctx_restore"][1])), 4):
            word = struct.unpack_from("<I", sdk, off + i)[0]
            if (word >> 22) & 0x3FF == 0b1010100101:  # ldp Xt1,Xt2,[Xn,#imm]
                imm = ((word >> 15) & 0x7F) * 8
                x1, x2, xn = word & 0x1F, (word >> 10) & 0x1F, (word >> 5) & 0x1F
                if xn == 0:
                    gp.update({(x1, imm), (x2, imm + 8)})
            elif (word >> 22) & 0x3FF == 0b0110110101:  # ldp Dt1,Dt2,[Xn,#imm]
                imm = ((word >> 15) & 0x7F) * 8
                d1, d2, xn = word & 0x1F, (word >> 10) & 0x1F, (word >> 5) & 0x1F
                if xn == 0:
                    fp.update({(d1, imm), (d2, imm + 8)})
            elif (word >> 22) & 0x3FF == 0b1111100101:  # ldr Xt,[Xn,#imm]
                imm = ((word >> 10) & 0xFFF) * 8
                reg, xn = word & 0x1F, (word >> 5) & 0x1F
                if xn == 0 and reg == 16:
                    sp_src = imm
                elif xn == 0 and reg == 30:
                    lr_src = imm
        for reg in range(8):
            self.assertIn((reg, reg * 8), gp)
            self.assertIn((reg, 0x110 + reg * 8), fp)
        for reg in (8, 18, 19, 22):
            self.assertIn((reg, reg * 8), gp)
        self.assertEqual(sp_src, 0xF8)
        self.assertEqual(lr_src, 0x100)
        self.assertEqual(sdk[off + 0x80:off + 0x8C].hex(), "000440a91f020091c0035fd6")

    def test_filesystem_wrappers_materialize_the_mount_table_sentinel(self):
        _, sdk, _ = self.read_image_pair("base")
        head = SDK_LAYOUT["save_mount_head"]
        info = self.symbol_tool.mod0(sdk)
        dyn = self.symbol_tool.dynamic(sdk, info["dynamic"])
        exports = {symbol["value"]: symbol["name"]
                   for symbol in self.symbol_tool.symbols(sdk, dyn)
                   if symbol["defined"]}
        for rva, symbol_name in FS_WRAPPERS.items():
            self.assertEqual(exports.get(rva), symbol_name)
        slots = self.symbol_tool.got_slots(sdk, dyn,
                                           self.symbol_tool.symbols(sdk, dyn))
        for slot, symbol_name in FS_MOUNT_METHODS.items():
            self.assertEqual(slots.get(slot), symbol_name)

        def adrp_add_target(adrp_at):
            adrp = struct.unpack_from("<I", sdk, adrp_at)[0]
            add = struct.unpack_from("<I", sdk, adrp_at + 4)[0]
            self.assertEqual(adrp & 0x9F000000, 0x90000000)
            self.assertEqual(add & 0x7F000000, 0x11000000)
            rd = adrp & 0x1F
            self.assertEqual(add & 0x1F, rd)
            self.assertEqual((add >> 5) & 0x1F, rd)
            encoded = (((adrp >> 5) & 0x7FFFF) << 2) | ((adrp >> 29) & 3)
            if encoded & (1 << 20):
                encoded -= 1 << 21
            page = (adrp_at & ~0xFFF) + (encoded << 12)
            immediate = (add >> 10) & 0xFFF
            if (add >> 22) & 1:
                immediate <<= 12
            return page + immediate

        # All three public wrappers pass this address as the MountTable
        # receiver (Register/Find) or derive its list field (Unregister).
        for at in (0xA28FC, 0xA2930, 0xA2950):
            with self.subTest(wrapper=hex(at)):
                self.assertEqual(adrp_add_target(at), head)

        self.assertEqual(head & ~0xFFF, info["module_object"])
        self.assertEqual(head - info["module_object"], 0x8F8)
        # MountTable::Find treats `this` as the circular sentinel: it reads
        # this+8 and terminates when the next link equals this.
        self.assertEqual(sdk[0x9C308:0x9C310].hex(), "f80640f91f0317eb")

    def test_friend_vtable_call_is_not_a_generic_frame_gadget(self):
        _, sdk, _ = self.read_image_pair("base")
        off, signature = GC_CALL_CANDIDATE
        self.assertEqual(sdk[off:off + len(bytes.fromhex(signature))].hex(),
                         signature)
        words = [struct.unpack_from("<I", sdk, off + n)[0]
                 for n in range(0, 0x44, 4)]
        self.assertEqual(words[0:2], [0xF9400328, 0xF9403508])
        self.assertEqual(words[5:10], [0xAA1903E0, 0xAA1503E1,
                                       0xAA1403E2, 0xAA1303E3,
                                       0xAA1F03E7])
        self.assertEqual(words[10], 0xD63F0100)  # blr x8
        self.assertIn(0x92407C08, words[11:])  # zero extend the return
        self.assertNotRegex(self.sdk_block, r"(?m)^\s*frame_call4\s*=")


class JapaneseEditionImageTests(unittest.TestCase):
    """The dumped Japanese 1.0.8 image is NOT the Western main image."""

    def setUp(self):
        main_path, sdk_path = JAPAN_ROOT / "main.flat.bin", JAPAN_ROOT / "sdk.flat.bin"
        if not main_path.is_file() or not sdk_path.is_file():
            self.skipTest("exact Japanese-edition flats unavailable")
        self.main, self.sdk = main_path.read_bytes(), sdk_path.read_bytes()
        self.assertEqual(hashlib.sha256(self.main).hexdigest(), JAPAN_IMAGE["main_sha256"])
        self.assertEqual(hashlib.sha256(self.sdk).hexdigest(), JAPAN_IMAGE["sdk_sha256"])

    def test_japanese_main_has_distinct_present_tail_and_memcpy_import(self):
        import games

        source = (HERE / "src/lua/launcher/offsets.lua").read_text()
        block = source.split(f'id = "{JAPAN_IMAGE["profile"]}"', 1)[1].split("\n    },", 1)[0]
        for field in ("present", "got_memcpy", "app_id"):
            self.assertRegex(block, rf"(?im)^\s*{field}\s*=\s*0x0*{JAPAN_IMAGE[field]:x},")
        self.assertIn('sdk = GRAVITY_CIRCUIT_SDK,', block)
        self.assertNotIn('signatures =', block)
        self.assertIn(f'present_tail = "{JAPAN_IMAGE["present_tail"]}"', block)
        pos = JAPAN_IMAGE["present"]
        self.assertEqual(self.main[pos:pos + 16].hex(), JAPAN_IMAGE["present_head"])
        at = pos + JAPAN_IMAGE["present_tail_offset"]
        self.assertEqual(self.main[at:at + 8].hex(), JAPAN_IMAGE["present_tail"])
        self.assertNotEqual(self.main[at:at + 8].hex(), ESHOP_BASE_TAIL)
        tool = load_symbol_tool()
        info = tool.mod0(self.main)
        self.assertEqual(info["mod0"], 0x8)
        dyn = tool.dynamic(self.main, info["dynamic"])
        self.assertEqual(tool.got_slots(self.main, dyn, tool.symbols(self.main, dyn))
                         .get(JAPAN_IMAGE["got_memcpy"]), "memcpy")
        self.assertEqual(struct.unpack_from("<Q", self.main, JAPAN_IMAGE["got_memcpy"])[0],
                         JAPAN_IMAGE["got_addend"])
        japan = games.GAMES["gravity-circuit-japan"]
        self.assertEqual((japan.app_id, japan.save_size, japan.journal_size),
                         (JAPAN_IMAGE["app_id"], JAPAN_IMAGE["save_size"],
                          JAPAN_IMAGE["journal_size"]))

    def test_japanese_sdk_gadgets_are_the_exact_shared_sdk(self):
        for name, (rva, signature) in SDK_GADGETS.items():
            with self.subTest(gadget=name):
                self.assertEqual(self.sdk[rva:rva + len(bytes.fromhex(signature))].hex(),
                                 signature)

    def test_japanese_control_declares_its_own_app_id_and_save_sizes(self):
        path = JAPAN_ROOT / "control.nacp"
        if not path.is_file():
            self.skipTest("private Japanese-edition control metadata unavailable")
        data = path.read_bytes()
        self.assertEqual(len(data), 0x4000)
        owner, size, journal = struct.unpack_from("<QQQ", data, 0x3078)
        self.assertEqual((owner, size, journal),
                         (JAPAN_IMAGE["app_id"], JAPAN_IMAGE["save_size"],
                          JAPAN_IMAGE["journal_size"]))
        self.assertEqual(data[0x3060:0x3070].split(b"\0", 1)[0], b"1.0.8")


if __name__ == "__main__":
    unittest.main()
