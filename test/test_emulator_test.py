"""Synthetic-only tests for the disposable emulator integration runner."""
from __future__ import annotations

import importlib.util
import json
import os
from pathlib import Path
import subprocess
import tempfile
import time
import unittest
from unittest import mock
import zipfile

ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("emulator_test", ROOT / "build/emulator_test.py")
assert SPEC and SPEC.loader
runner = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(runner)


class ProfileTests(unittest.TestCase):
    def test_profile_requires_private_inputs_and_clean_save(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            exe, image, keys, firmware = (root / n for n in ("exe", "image", "keys", "firmware"))
            exe.write_text("fake executable")
            exe.chmod(0o700)
            image.write_bytes(b"not a real title")
            keys.write_text("synthetic")
            with zipfile.ZipFile(firmware, "w") as z:
                z.writestr("test", "fixture")
            template = root / "template"
            (template / "system").mkdir(parents=True)
            (template / "system" / "item").write_text("mock")
            (template / "save").mkdir()
            (template / "keys").write_text("mock")
            config = root / "profile.json"
            data = {"runs": str(root / "runs"), "keys": str(keys), "firmware": str(firmware),
                    "cases": {"base": {"game": "balatro", "image": str(image),
                                        "template": str(template),
                                        "save_relatives": ["save"], "keys_relative": "keys",
                                        "system_content_relative": "system", "emulator_log_relative": "log/emulator.txt",
                                        "title_label": "1.0.1f",
                                        "image_sha256": "0" * 64,
                                        "profile": "balatro-1.0.1f", "rpc_host": "127.0.0.1",
                                        "rpc_mode": "main", "ftp_mode": "main",
                                        "baseline_ready_pattern": "Message: SYNTHETIC READY"}}}
            config.write_text(json.dumps(data))
            # The emulator is never named in a profile; the test shell
            # provides it. Point the resolver at the fixture exe instead.
            with mock.patch.dict(os.environ, {"LAUNCHER_EMULATOR": str(exe)}):
                loaded = runner.load_profile(config)
                self.assertEqual(list(loaded["cases"]), ["base"])
                self.assertEqual(loaded["executable"], exe)
                data["cases"]["base"]["save_relatives"] = ["../outside"]
                config.write_text(json.dumps(data))
                with self.assertRaises(ValueError):
                    runner.load_profile(config)
                data["cases"]["base"]["save_relatives"] = ["save"]
                data["runs"] = str(template / "runs")
                config.write_text(json.dumps(data))
                with self.assertRaises(ValueError):
                    runner.load_profile(config)
                # A profile that still names an emulator is refused.
                data["runs"] = str(root / "runs")
                data["executable"] = str(exe)
                config.write_text(json.dumps(data))
                with self.assertRaises(ValueError):
                    runner.load_profile(config)

    def test_symlink_cannot_escape_clone(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp) / "root"
            root.mkdir()
            (root / "escape").symlink_to(Path(temp))
            with self.assertRaises(ValueError):
                runner.within(root, "escape/elsewhere")
            self.assertEqual(runner.within(root, "normal/file"), root / "normal/file")

    def test_staging_excludes_metadata_and_refuses_existing_or_foreign_files(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            archive, save = root / "fixture.zip", root / "save"
            save.mkdir()
            with zipfile.ZipFile(archive, "w") as z:
                z.writestr(".nx_save_meta.bin", b"metadata")
                z.writestr(".test/main.lua", b"return 1")
                z.writestr(".test/launcher/app.lua", b"return 2")
            staged = runner.stage_archive(archive, save, ".test")
            self.assertEqual(staged["main.lua"], b"return 1")
            self.assertEqual((save / ".test/launcher/app.lua").read_bytes(), b"return 2")
            self.assertFalse((save / ".nx_save_meta.bin").exists())
            self.assertFalse((save / "main.lua").exists(), "save identity must be retained")
            with self.assertRaises(runner.TestFailure):
                runner.stage_archive(archive, save, ".test")
            with zipfile.ZipFile(archive, "a") as z:
                z.writestr("different/file", b"foreign")
            empty = root / "empty"
            empty.mkdir()
            with self.assertRaises(runner.TestFailure):
                runner.stage_archive(archive, empty, ".test")
            self.assertEqual(list(empty.iterdir()), [])

    @staticmethod
    def clock_samples(**change):
        """Six healthy readings: worker, main, worker, main, a window, worker, main."""
        zero, epoch = 4.0, 1797187857.0
        samples = []
        for index, (target, at) in enumerate((("worker", 10.0), ("main", 10.1), ("worker", 10.2),
                                              ("main", 10.3), ("worker", 11.4), ("main", 11.5))):
            uptime = at - zero
            samples.append({
                "target": target, "before": at - 0.01, "after": at + 0.01,
                "host_before": epoch + uptime - 0.01, "host_after": epoch + uptime + 0.01,
                "reading": {"timer": at, "uptime": uptime, "wall": epoch + uptime,
                            "os_time": int(epoch + uptime), "os_clock": uptime,
                            "os_date": time.strftime("%Y-%m-%d %H:%M:%S",
                                                     time.gmtime(int(epoch + uptime)))}})
        for index, fields in change.items():
            samples[int(index[1:])]["reading"].update(fields)
        return samples

    def test_timekeeping_accepts_one_timeline_at_the_real_rate(self):
        self.assertEqual(runner.clock_failures(self.clock_samples(), 0), [])
        # The guest clock may be configured ahead of the host.
        ahead = self.clock_samples()
        for sample in ahead:
            sample["reading"]["wall"] += 3600
            sample["reading"]["os_time"] += 3600
            sample["reading"]["os_date"] = time.strftime(
                "%Y-%m-%d %H:%M:%S", time.gmtime(sample["reading"]["os_time"]))
        self.assertEqual(runner.clock_failures(ahead, 3600), [])

    def test_timekeeping_rejects_each_way_a_clock_can_be_wrong(self):
        def wrong(**change):
            return " ".join(runner.clock_failures(self.clock_samples(**change), 0))
        # A worker counting from its own start instead of main's zero.
        self.assertIn("different timer readings", wrong(s2={"uptime": 0.2, "os_clock": 0.2}))
        # Time going backwards between two states.
        self.assertIn("uptime went from", wrong(s1={"uptime": 5.0}))
        # os.clock() as libc leaves it: a constant.
        self.assertIn("os.clock()", wrong(s3={"os_clock": -1e-06}))
        # A timer running at the wrong rate (a mis-scaled tick frequency).
        fast = self.clock_samples()
        for sample in fast[4:]:
            sample["reading"]["uptime"] += 0.5
            sample["reading"]["os_clock"] += 0.5
            sample["reading"]["timer"] += 0.5
        self.assertIn("uptime advanced", " ".join(runner.clock_failures(fast, 0)))
        # libc's seconds-since-boot instead of the real clock.
        self.assertIn("wall clock is", wrong(s1={"wall": 27.0, "os_time": 27,
                                                 "os_date": "1970-01-01 00:00:27"}))
        self.assertIn("os.time()", wrong(s3={"os_time": 27}))
        self.assertIn("os.date()", wrong(s3={"os_date": "1970-01-01 00:00:27"}))
        # A state that was never told the wall time.
        self.assertIn("no wall", wrong(s0={"wall": None}))
        # States that disagree on when uptime zero was.
        self.assertIn("disagree on the wall time", wrong(s4={"wall": 1797187857.0 + 7.4 + 1.5}))

    def test_passthrough_chord_maps_to_keyboard_keys(self):
        self.assertEqual(runner._xkey("Q"), "q")
        self.assertEqual(runner._xkey("Minus"), "minus")
        self.assertEqual(runner._xkey("F8"), "F8")
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            (root / "Config.json").write_text(json.dumps({
                "enable_keyboard": False, "disable_input_when_out_of_focus": True,
                "input_config": [{"backend": "WindowKeyboard",
                                  "left_joycon_stick": {"stick_down": "S"},
                                  "right_joycon_stick": {"stick_down": "K"},
                                  "left_joycon": {"button_zl": "Q"},
                                  "right_joycon": {"button_zr": "O"}}]}))
            keys = runner.enable_keyboard_player(root, ["zl"])
            self.assertEqual(keys, ["q"])
            # The launcher's default chords are stick directions.
            self.assertEqual(runner.enable_keyboard_player(root, ["ls_down"]), ["s"])
            self.assertEqual(runner.enable_keyboard_player(root, ["rs_down"]), ["k"])
            self.assertEqual(runner.enable_keyboard_player(root, ["zl", "zr"]), ["q", "o"])
            # The clone is reconfigured so the keyboard player is active.
            cfg = json.loads((root / "Config.json").read_text())
            self.assertTrue(cfg["enable_keyboard"])
            self.assertFalse(cfg["disable_input_when_out_of_focus"])
            # An unbound button is refused, not silently held as nothing.
            (root / "Config.json").write_text(json.dumps({
                "enable_keyboard": False, "input_config": [
                    {"backend": "WindowKeyboard", "left_joycon": {"button_zl": "Unbound"}}]}))
            with self.assertRaises(runner.TestFailure):
                runner.enable_keyboard_player(root, ["zl"])

    def test_patch_gate_rejects_wrong_version_and_requires_process_survival(self):
        with tempfile.TemporaryDirectory() as temp:
            log = Path(temp) / "emulator.log"
            process = mock.Mock()
            process.poll.return_value = None
            log.write_text("Application Loaded: Fixture v1.0.1f [0100cd801ce5e000]\n")
            with self.assertRaises(runner.TestFailure):
                runner.wait_for_log(process, log, 0x0100CD801CE5E000, "1.0.1o", 0)
            runner.wait_for_log(process, log, 0x0100CD801CE5E000, "1.0.1f", float("inf"))
            process.poll.return_value = 1
            with self.assertRaises(runner.TestFailure):
                runner.wait_for_log(process, log, 0x0100CD801CE5E000, "1.0.1f", float("inf"))

    def test_baseline_requires_a_positive_event_beyond_title_load(self):
        with tempfile.TemporaryDirectory() as temp:
            log = Path(temp) / "emulator.log"
            log.write_text("Application Loaded: Fixture v1.0 [0100cd801ce5e000]\n"
                           "Message: SYNTHETIC READY\n")
            process = mock.Mock()
            process.poll.return_value = None
            runner.wait_for_baseline_ready(process, log, log, "Message: SYNTHETIC READY",
                                           float("inf"))
            # A burst of guest logs must not push an early positive event
            # out of a bounded overlap window before it is searched.
            log.write_text("Message: SYNTHETIC READY\n" + "chatty guest\n" * 1000)
            runner.wait_for_baseline_ready(process, log, log, "Message: SYNTHETIC READY",
                                           float("inf"))
            with self.assertRaises(runner.TestFailure):
                runner.wait_for_baseline_ready(process, log, log, "Message: NOT READY", 0)

    def test_emulator_host_exception_is_never_a_successful_baseline(self):
        with tempfile.TemporaryDirectory() as temp:
            log = Path(temp) / "emulator.log"
            log.write_text("Application Loaded: Fixture v1.0 [0100cd801ce5e000]\n"
                           "Unhandled exception. Unexpected API error ErrorOutOfHostMemory\n")
            with self.assertRaises(runner.TestFailure):
                runner._check_host_fatal(log)
            process = mock.Mock()
            process.poll.return_value = None
            with self.assertRaises(runner.TestFailure):
                runner.wait_for_log(process, log, 0x0100CD801CE5E000, "1.0", float("inf"))

    def test_all_live_probe_sources_compile_and_profile_capabilities_are_declared(self):
        subprocess.run(["luajit", "-b", str(runner.PROBE_SOURCE), "/dev/null"],
                       check=True, capture_output=True)
        source = runner.PROBE_SOURCE.read_text()
        for name in ("image", "memcpy", "savedata", *runner.FEATURES):
            with self.subTest(probe=name):
                self.assertIn(f"function M.{name}()", source)
                self.assertIn(name, runner.probe_chunk(name))
        with self.assertRaises(ValueError):
            runner.probe_chunk("untrusted_user_method")
        proc = subprocess.run(["luajit", "-e", """
            package.path='src/lua/?.lua;'..package.path
            for _,p in ipairs(require('launcher.offsets').profiles) do
                print(p.id..'|'..tostring(p.sdk.svc_get_service~=nil)..'|'
                      ..tostring(p.sdk.account_list_users~=nil)..'|'
                      ..tostring(p.sdk.frame_call4~=nil or
                        (p.sdk.frame_ctx_loader~=nil and
                         p.sdk.frame_capture64~=nil and
                         p.sdk.ctx_restore~=nil and
                         p.sdk.fiber_pop_gp~=nil))..'|'
                      ..tostring(p.sdk.svc_create_thread~=nil)..'|'
                      ..tostring(p.sdk.svc_wait~=nil))
            end
        """], cwd=ROOT, check=True, capture_output=True, text=True)
        found = set()
        for row in proc.stdout.splitlines():
            name, *flags = row.split("|")
            found.add(name)
            expected = runner.PROFILE_FEATURES[name]
            self.assertEqual(flags, [str(expected[key]).lower() for key in
                                     ("service", "accounts", "frames", "threads", "sync")])
        self.assertEqual(found, set(runner.PROFILE_FEATURES))

    def test_live_probe_requires_declared_offset_family_and_records_progress(self):
        client = mock.MagicMock()
        client.__enter__.return_value = client
        observed = []
        # Every supported profile now has full parity, so the "correctly
        # unavailable" branch is driven with a synthetic profile that lacks
        # one feature rather than a real image.
        synthetic = {name: name != "service" for name in runner.FEATURES}
        with mock.patch.object(runner, "LauncherClient", return_value=client), \
             mock.patch.object(runner, "probe_chunk", side_effect=lambda name: name), \
             mock.patch.dict(runner.PROFILE_FEATURES, {"synthetic": synthetic}):
            client.eval.side_effect = lambda name, **_: {
                "ok": True,
                "available": synthetic.get(name, True),
                "count": 9,
                **({"profile": "synthetic", "main_resolved": True,
                    "sdk_resolved": True} if name == "image" else {}),
                **({"barrier_offset": 0x12B004} if name == "sync" else {}),
            }
            checks = runner.check_live_probes("127.0.0.1", "synthetic", "main",
                                             record=observed.append)
            self.assertEqual(checks, observed)
            self.assertIn("main/service: correctly unavailable", observed)
            client.eval.side_effect = lambda name, **_: {"ok": True, "available": False}
            with self.assertRaises(runner.TestFailure):
                runner.check_live_probes("127.0.0.1", "balatro-1.0.1o", "worker")

    def test_either_mode_resolves_real_worker_and_checks_worker_offsets(self):
        client = mock.MagicMock()
        client.__enter__.return_value = client
        client.ping.return_value = {"host": "worker"}
        client.eval.side_effect = lambda name, **_: {
            "ok": True, "available": True, "count": 34,
            **({"profile": "arco-v0+v1.2.0", "main_resolved": True,
                "sdk_resolved": True} if name == "image" else {}),
            **({"barrier_offset": 0x12B004} if name == "sync" else {}),
        }
        with mock.patch.object(runner, "LauncherClient", return_value=client), \
             mock.patch.object(runner, "probe_chunk", side_effect=lambda name: name):
            checks = runner.check_live_probes("127.0.0.1", "arco-v0+v1.2.0", "either")
        self.assertTrue(any(line.startswith("worker/image:") for line in checks))
        self.assertTrue(any(call.kwargs.get("target") == "worker"
                            for call in client.eval.call_args_list))

    def test_rpc_pipeline_verifies_wire_order_not_just_connection(self):
        replies = [json.dumps({"jsonrpc": "2.0", "id": id,
                               "result": {"protocol": "JSONRPC/1"}}).encode() for id in (701, 702)]
        received = bytearray(b"".join(runner.frame(reply) for reply in replies))
        sent = []
        sock = mock.MagicMock()
        sock.__enter__.return_value = sock
        sock.sendall.side_effect = sent.append
        def recv(size):
            chunk = bytes(received[:size])
            del received[:size]
            return chunk
        sock.recv.side_effect = recv
        with mock.patch.object(runner.socket, "create_connection", return_value=sock):
            self.assertEqual(len(runner.check_rpc_pipeline("127.0.0.1")), 1)
        self.assertTrue(sent[0].startswith(runner.OPENER))
        self.assertEqual(received, b"")

    def test_rpc_requires_archive_fingerprint_and_resolved_profile(self):
        process = mock.Mock()
        process.poll.return_value = None
        client = mock.MagicMock()
        client.__enter__.return_value = client
        client.attest.return_value = {"build": "expected"}
        client.ping.return_value = {"host": "main"}
        client.eval.side_effect = ["balatro-1.0.1f", "balatro", False, "serving", True, 42,
                                   {"w": 1280, "h": 720}]
        with mock.patch.object(runner, "LauncherClient", return_value=client):
            checks = runner.wait_for_rpc(process, "127.0.0.1", "expected",
                                         "balatro-1.0.1f", "balatro", float("inf"))
        self.assertEqual(len(checks), 1)
        client.attest.return_value = {"build": "stale"}
        with mock.patch.object(runner, "LauncherClient", return_value=client):
            with self.assertRaises(runner.TestFailure):
                runner.wait_for_rpc(process, "127.0.0.1", "expected",
                                    "balatro-1.0.1f", "balatro", float("inf"))


if __name__ == "__main__":
    unittest.main()
