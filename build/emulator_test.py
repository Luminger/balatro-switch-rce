#!/usr/bin/env python3
"""Private-profile, disposable emulator integration tests for the shared launcher.

The repository contains no title content, key material, firmware, private
profile or save. A user-provisioned JSON profile supplies all of those paths.
This tool NEVER installs titles, keys or firmware and NEVER modifies its
source template; each case uses a new, untracked clone.
"""
from __future__ import annotations

import argparse
import contextlib
import ftplib
import hashlib
import io
import json
import os
from pathlib import Path, PurePosixPath
import re
import secrets
import shutil
import signal
import threading
import socket
import subprocess
import sys
import tempfile
import time
import zipfile

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "build"))
sys.path.insert(0, str(ROOT / "clients" / "python"))
import build  # noqa: E402
import games  # noqa: E402
from loverce_rpc import (  # noqa: E402
    DEFAULT_PORT, LauncherClient, LogFollower, RpcError, RpcTransportError, OPENER, frame)

# Per-image capability expectations are independent of what a running image
# reports. Missing an offset cannot silently turn a release feature into an
# optional skip. A newly supported image must be added explicitly here.
CORE_FEATURES = ("service", "accounts", "mounts", "frames", "threads", "sync",
                 "account_fsp")
DEEP_ACCOUNT_FEATURES = ("account_count_ipc", "account_profile_trace", "account_profile_open",
                         "account_nickname", "account_survey")
FEATURES = CORE_FEATURES + DEEP_ACCOUNT_FEATURES
PROFILE_FEATURES = {
    # Balatro f now declares the same service/account/mount offsets as Arco
    # (symbol-verified in the pinned SDK), so it reaches full feature parity.
    "balatro-1.0.1f": {name: True for name in FEATURES},
    "balatro-1.0.1o": {name: True for name in FEATURES},
    # GC runs the context frame backend; the threads probe spawns raw kernel
    # threads that execute those frames with no interpreter.
    "gravity-circuit-v1.0": {name: True for name in FEATURES},
    "gravity-circuit-v1.2.1": {name: True for name in FEATURES},
    "gravity-circuit-japan-v1.0.8": {name: True for name in FEATURES},
    "arco-v0+v1.2.0": {name: True for name in FEATURES},
}
PROBE_SOURCE = ROOT / "test" / "live_probes.lua"


class TestFailure(RuntimeError):
    pass


def within(root: Path, relative: str) -> Path:
    """Resolve a user-supplied profile-relative path, never outside the clone."""
    parts = PurePosixPath(relative)
    if not relative or parts.is_absolute() or any(p in ("", ".", "..") for p in relative.split("/")):
        raise ValueError("profile path must be a nonempty relative path without dot components")
    candidate = root.joinpath(*parts.parts)
    if not candidate.resolve().is_relative_to(root.resolve()):
        raise ValueError("profile path escapes its root through a symlink")
    return candidate


def _external_path(value: str, config: Path) -> Path:
    p = Path(value).expanduser()
    return (p if p.is_absolute() else config.parent / p).resolve()


def resolve_emulator() -> Path:
    """The ONE emulator every profile runs on: the session-fixed Ryubing the
    `.#emulator` dev shell puts on PATH. A profile never names an emulator,
    so two profiles cannot drift onto different builds. $LAUNCHER_EMULATOR
    overrides for a one-off, but the default is the shell's."""
    override = os.environ.get("LAUNCHER_EMULATOR")
    if override:
        path = Path(override).expanduser()
        if not (path.is_file() and os.access(path, os.X_OK)):
            raise ValueError("$LAUNCHER_EMULATOR is not an executable file")
        return path
    found = shutil.which("Ryujinx.sh") or shutil.which("Ryujinx")
    if not found:
        raise ValueError("no emulator on PATH; run inside `nix develop .#emulator` "
                         "or set $LAUNCHER_EMULATOR")
    return Path(found)


def load_profile(filename: Path) -> dict:
    """All private paths and patch claims come from the user's ignored file.
    The emulator is NOT one of them: it comes from the test shell, so every
    profile runs on the same build."""
    filename = filename.expanduser().resolve()
    data = json.loads(filename.read_text())
    if set(data) != {"runs", "keys", "firmware", "cases"}:
        raise ValueError("profile requires runs, keys, firmware and cases only")
    for key in ("runs", "keys", "firmware"):
        data[key] = _external_path(data[key], filename)
    data["executable"] = resolve_emulator()
    if not data["keys"].is_file() or not zipfile.is_zipfile(data["firmware"]):
        raise ValueError("private keys or firmware archive are absent/invalid")
    if not isinstance(data["cases"], dict) or not data["cases"]:
        raise ValueError("profile must declare at least one patch case")
    for label, case in data["cases"].items():
        if not re.fullmatch(r"[a-z0-9][a-z0-9_.-]{0,40}", label):
            raise ValueError("invalid case label")
        if set(case) != {"game", "image", "image_sha256", "template", "save_relatives",
                         "keys_relative", "system_content_relative", "emulator_log_relative",
                         "title_label", "profile", "rpc_host", "rpc_mode", "ftp_mode",
                         "baseline_ready_pattern"}:
            raise ValueError(f"{label}: incomplete or unexpected case fields")
        if case["game"] not in games.GAMES or not isinstance(case["title_label"], str) or not re.fullmatch(r"[\w.+-]{1,60}", case["title_label"]):
            raise ValueError(f"{label}: unknown game or invalid emulator title label")
        if not isinstance(case["image_sha256"], str) or not re.fullmatch(r"[0-9a-f]{64}", case["image_sha256"]):
            raise ValueError(f"{label}: exact game-image SHA-256 required")
        for field in ("image", "template"):
            case[field] = _external_path(case[field], filename)
        if not case["template"].is_dir() or not case["image"].is_file():
            raise ValueError(f"{label}: user-supplied template or game image absent")
        if case["template"] == data["runs"] or data["runs"].is_relative_to(case["template"]):
            raise ValueError(f"{label}: run output must not live inside the immutable template")
        if case["profile"] not in PROFILE_FEATURES:
            raise ValueError(f"{label}: no independently declared feature matrix for image profile")
        for field in ("keys_relative", "system_content_relative", "emulator_log_relative"):
            within(case["template"], case[field])
        if (not isinstance(case["save_relatives"], list) or not case["save_relatives"]
                or len(set(case["save_relatives"])) != len(case["save_relatives"])):
            raise ValueError(f"{label}: expected distinct save-slot paths")
        for relative in case["save_relatives"]:
            if not isinstance(relative, str):
                raise ValueError(f"{label}: save-slot path must be a string")
            within(case["template"], relative)
            if not (case["template"] / relative).is_dir():
                raise ValueError(f"{label}: user must provision each save slot in the template")
        if not (case["template"] / case["keys_relative"]).is_file():
            raise ValueError(f"{label}: template has no provisioned keys")
        content = case["template"] / case["system_content_relative"]
        if not content.is_dir() or not any(content.iterdir()):
            raise ValueError(f"{label}: template has no installed system content")
        if not isinstance(case["rpc_host"], str) or not case["rpc_host"]:
            raise ValueError(f"{label}: RPC host must be nonempty")
        for field in ("rpc_mode", "ftp_mode"):
            if case[field] not in ("main", "worker", "either"):
                raise ValueError(f"{label}: {field} must be main, worker or either")
        pattern = case["baseline_ready_pattern"]
        if not isinstance(pattern, str) or not (4 <= len(pattern) <= 200):
            raise ValueError(f"{label}: baseline needs a private, known-positive ready pattern")
        try:
            re.compile(pattern)
        except re.error as exc:
            raise ValueError(f"{label}: invalid baseline readiness pattern") from exc
        if "Application Loaded" in pattern:
            raise ValueError(f"{label}: title-load marker is not a readiness oracle")
    return data


# How long a passthrough boot is watched for the launcher. The launcher
# serves about ten seconds after the title loads; this is several times that.
PASSTHROUGH_WATCH_SECONDS = 45


def has_launcher_separator(image) -> bool:
    """Is this guest frame the launcher's console?

    The launcher's magenta separator closes its status bar across the whole
    frame, near the top. Nothing a game draws does that.
    """
    image = image.convert("RGB")
    width, height = image.size
    for y in range(8, height // 6):
        magenta = sum(1 for x in range(width)
                      if (lambda p: p[0] > 170 and p[1] < 90 and p[2] > 80)(image.getpixel((x, y))))
        if magenta >= width * 0.98:
            return True
    return False


def drawn_fraction(image) -> float:
    """How much of a frame is something other than its most common colour.

    A title that draws nothing presents one colour. A menu on a black
    background is a few percent; a blank frame is none.
    """
    small = image.convert("RGB").resize((320, 180))
    colours = small.getcolors(320 * 180) or []
    background = max((count for count, _ in colours), default=320 * 180)
    return 1.0 - background / (320 * 180)


def save_files(slot: Path) -> dict[str, str]:
    """Every file under a save slot, relative to it, with a digest of its contents."""
    return {str(path.relative_to(slot)): hashlib.sha256(path.read_bytes()).hexdigest()
            for path in slot.rglob("*") if path.is_file()}


def stage_archive(archive: Path, target: Path, identity: str) -> dict[str, bytes]:
    """Copy only the built save payload, excluding JKSV metadata and directories."""
    if not target.is_dir():
        raise TestFailure("user-provisioned save container absent")
    staged: dict[str, bytes] = {}
    with zipfile.ZipFile(archive) as source:
        destinations = []
        for member in source.infolist():
            if member.filename == build.META:
                continue
            prefix = identity + "/"
            if not member.filename.startswith(prefix) or member.is_dir():
                raise TestFailure("archive contains a member outside the declared save identity")
            rel = member.filename[len(prefix):]
            # The save container is ABOVE LÖVE's identity directory. Keep
            # that directory: dropping it boots the original game instead.
            dest = within(target, member.filename)
            if dest.exists() or rel in staged:
                raise TestFailure("template already contains a launcher file or archive repeats one")
            staged[rel] = source.read(member)
            destinations.append((dest, rel))
        # Validate the WHOLE archive before writing anything to the clone.
        for dest, rel in destinations:
            dest.parent.mkdir(parents=True, exist_ok=True)
            dest.write_bytes(staged[rel])
    if not staged:
        raise TestFailure("archive has no launcher payload")
    return staged


def _sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for part in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(part)
    return digest.hexdigest()


def _log_text(log: Path) -> str:
    if log.is_dir():
        return "\n".join(p.read_text(errors="replace") for p in log.iterdir()
                         if p.is_file() and p.suffix in (".log", ".txt"))
    return log.read_text(errors="replace") if log.exists() else ""


def _log_delta(log: Path, cursor: dict[Path, int]) -> str:
    """Consume only newly appended log bytes; a chatty guest stays O(n)."""
    paths = ([p for p in log.iterdir() if p.is_file() and p.suffix in (".log", ".txt")]
             if log.is_dir() else [log])
    out = []
    for path in paths:
        if not path.is_file():
            continue
        start = cursor.get(path, 0)
        with path.open("rb") as stream:
            stream.seek(0, os.SEEK_END)
            if stream.tell() < start:
                start = 0
            stream.seek(start)
            out.append(stream.read().decode("utf-8", "replace"))
            cursor[path] = stream.tell()
    return "\n".join(out)


def _check_host_fatal(*logs: Path) -> None:
    for log in logs:
        text = _log_text(log)
        if "Unhandled exception." in text or "ErrorOutOfHostMemory" in text:
            raise TestFailure("emulator host reported a fatal error; consult the private log")


def wait_for_log(process: subprocess.Popen, log: Path, app_id: int,
                 title_label: str, deadline: float, fallback_log: Path | None = None) -> None:
    # Emulator logs contain a display version, not the update CNMT integer.
    # The resolved code profile is checked via RPC.
    pattern = re.compile(r"Application Loaded:.*\bv" + re.escape(title_label)
                         + r"\s*\[" + f"{app_id:016x}" + r"\]", re.IGNORECASE)
    while time.monotonic() < deadline:
        if process.poll() is not None:
            raise TestFailure("emulator exited before loading the expected image")
        _check_host_fatal(*(p for p in (log, fallback_log) if p is not None))
        text = _log_text(log)
        if fallback_log and fallback_log != log:
            text += "\n" + _log_text(fallback_log)
        if pattern.search(text):
            return
        time.sleep(0.25)
    raise TestFailure("emulator log never identified the requested application AND patch")


def wait_for_baseline_ready(process: subprocess.Popen, log: Path,
                            fallback: Path, pattern: str, deadline: float) -> None:
    ready = re.compile(pattern)
    cursor: dict[Path, int] = {}
    overlap = ""
    while time.monotonic() < deadline:
        if process.poll() is not None:
            raise TestFailure("vanilla emulator title died before its readiness event")
        delta = _log_delta(log, cursor) + "\n" + _log_delta(fallback, cursor)
        if "Unhandled exception." in delta or "ErrorOutOfHostMemory" in delta:
            raise TestFailure("vanilla emulator host reported a fatal error")
        fresh = overlap + delta
        if ready.search(fresh):
            return
        overlap = fresh[-4096:]  # retain split-line matches for the next append
        time.sleep(0.25)  # poll the external event, never sleep a fixed observation window
    raise TestFailure("vanilla title did not emit its declared readiness event")


def wait_for_rpc(process: subprocess.Popen, host: str, build_id: str,
                 profile: str, game: str, deadline: float,
                 logs: tuple[Path, ...] = (), expected_mode: str = "either",
                 expected_ftp_mode: str = "either", wait_serving: bool = False,
                 timing=None) -> list[str]:
    failures: list[str] = []
    began = time.monotonic()
    while time.monotonic() < deadline:
        _check_host_fatal(*logs)
        if process.poll() is not None:
            raise TestFailure("emulator exited before RPC became ready")
        try:
            with LauncherClient(host, timeout=2) as rpc:
                attested = rpc.attest()
                if attested.get("build") != build_id:
                    raise TestFailure("RPC answered with a DIFFERENT archive fingerprint")
                if timing is not None:
                    timing["listener_to_attest"] = round(time.monotonic() - began, 3)
                checked = time.monotonic()
                found = rpc.eval("return __LAUNCHER.info.profile", target="main", timeout=4)
                if found != profile:
                    raise TestFailure("RPC selected a different native image profile")
                if rpc.eval("return __LAUNCHER.info.game", target="main", timeout=4) != game:
                    raise TestFailure("RPC reports a different game")
                mode = rpc.ping().get("host")
                if mode not in ("main", "worker") or (expected_mode != "either" and mode != expected_mode):
                    raise TestFailure("RPC hosting mode differed from the declared image expectation")
                ftp_running = rpc.eval("return __LAUNCHER.ftp_worker ~= nil", target="main", timeout=4)
                ftp_mode = "worker" if ftp_running is True else "main"
                if expected_ftp_mode != "either" and ftp_mode != expected_ftp_mode:
                    raise TestFailure("FTP hosting mode differed from the declared image expectation")
                state = rpc.eval("return __LAUNCHER.state", target="main", timeout=4)
                if state != "serving":
                    if wait_serving and state == "connecting":
                        time.sleep(0.3)
                        continue
                    raise TestFailure("launcher does not report a serving main thread")
                if rpc.eval("return love.ffi.native_ready()", target="main", timeout=4) is not True:
                    raise TestFailure("native chain byte preflight did not pass")
                if rpc.eval("return 21*2", target="main", timeout=4) != 42:
                    raise TestFailure("main-thread evaluation returned a wrong result")
                size = rpc.eval("return {w=love.graphics.getWidth(),h=love.graphics.getHeight()}",
                                target="main", timeout=4)
                if not isinstance(size, dict) or size.get("w", 0) <= 0 or size.get("h", 0) <= 0:
                    raise TestFailure("title has no nonzero launcher display")
                if timing is not None:
                    timing["main_state_checks"] = round(time.monotonic() - checked, 3)
                failures.append("RPC: attested build, image profile, serving state, native chain, display and main evaluation; RPC=" + mode + " FTP=" + ftp_mode)
                return failures
        except (OSError, RpcTransportError, RpcError):
            time.sleep(0.4)
    raise TestFailure("RPC was not ready before the deadline")


def probe_chunk(name: str) -> str:
    if name not in ("image", "memcpy", "savedata", *FEATURES):
        raise ValueError("unrecognized live probe")
    # The source never leaves this repository as a file: it is evaluated in
    # one VM for this one request and disappears when the process exits.
    return ("local probes = (function()\n" + PROBE_SOURCE.read_text() +
            "\nend)()\nreturn probes[" + json.dumps(name) + "]()")


def check_live_probes(host: str, profile: str, rpc_mode: str,
                      record=None, build_id: str | None = None, timing=None) -> list[str]:
    expected = PROFILE_FEATURES[profile]
    checks = []
    with LauncherClient(host, timeout=30) as rpc:
        actual_mode = rpc.ping().get("host") if rpc_mode == "either" else rpc_mode
        if actual_mode not in ("main", "worker"):
            raise TestFailure("RPC did not identify its actual serving VM")
        targets = ("main", "worker") if actual_mode == "worker" else ("main",)
        for target in targets:
            for name in (("image", "memcpy", "savedata", *CORE_FEATURES)
                         if target == "main" else ("image", "memcpy")):
                probe_start = time.monotonic()
                try:
                    result = rpc.eval(probe_chunk(name), target=target, timeout=25)
                except (RpcError, RpcTransportError) as exc:
                    raise TestFailure(f"{target}/{name}: live RPC probe did not answer: {exc}") from exc
                if not isinstance(result, dict) or result.get("ok") is not True:
                    raise TestFailure(f"{target}/{name}: live image probe failed: {result!r}")
                available = result.get("available")
                required = expected[name] if name in expected else True
                if name == "image" and (result.get("profile") != profile
                                        or result.get("main_resolved") is not True
                                        or result.get("sdk_resolved") is not True):
                    raise TestFailure(f"{target}: resolved image differs from the selected profile: {result!r}")
                if name == "savedata" and build_id and result.get("build") != build_id:
                    raise TestFailure("running savedata build differs from tested archive")
                if available is not required:
                    raise TestFailure(f"{target}/{name}: declared capability disagrees with image: {result!r}")
                if name == "sync" and required and (
                    not isinstance(result.get("barrier_offset"), int)
                    or result["barrier_offset"] <= 0
                ):
                    raise TestFailure("selected image did not resolve a barrier offset")
                line = f"{target}/{name}: " + (
                    f"validated ({result.get('count', result.get('bytes', 1))})" if required
                    else "correctly unavailable")
                if name == "sync" and required:
                    line += f" barrier=+0x{result['barrier_offset']:x}"
                checks.append(line)
                if record:
                    record(line)
                if timing:
                    timing(f"{target}/{name}", round(time.monotonic() - probe_start, 3))
    return checks


def check_account_session_reuse(host: str, record) -> None:
    """Two identical benign reads isolate closed-session lifecycle from GetProfile."""
    with LauncherClient(host, timeout=20) as rpc:
        for attempt in (1, 2):
            try:
                result = rpc.eval(probe_chunk("account_count_ipc"), target="main", timeout=12)
            except (RpcError, RpcTransportError) as exc:
                raise TestFailure(f"account count on session {attempt} did not answer: {exc}") from exc
            if not isinstance(result, dict) or result.get("ok") is not True or result.get("available") is not True:
                raise TestFailure(f"account count on session {attempt} failed: {result!r}")
            record(f"account session {attempt}: count IPC returned")


# One reading of every clock a payload can reach, in whichever VM runs it.
CLOCK_CHUNK = """
local log = require("launcher.log")
return {timer = love.timer and love.timer.getTime(), uptime = log.uptime(),
        wall = log.wall(), os_time = os.time(), os_clock = os.clock(),
        os_date = os.date("!%Y-%m-%d %H:%M:%S", os.time())}
"""
CLOCK_WINDOW_SECONDS = 1.0
# The SDK reports whole seconds and the guest clock is the host's plus the
# clone's configured offset; a few seconds is the honest bound on agreement.
WALL_TOLERANCE_SECONDS = 3.0


def clock_failures(samples: list[dict], guest_offset: float) -> list[str]:
    """What is wrong with a series of clock readings, in the order taken.

    Each sample is {"target", "reading", "before", "after", "host_before",
    "host_after"}: the reading the console returned, bracketed by this host's
    monotonic clock and wall clock. Empty when everything agrees.
    """
    wrong = []
    for sample in samples:
        reading = sample["reading"]
        missing = [key for key in ("timer", "uptime", "wall", "os_time", "os_clock", "os_date")
                   if not isinstance(reading, dict) or reading.get(key) is None]
        if missing:
            wrong.append(f"{sample['target']}: no {', '.join(missing)}")
    if wrong:
        return wrong

    # ONE monotonic timeline: readings taken one after another, in main and
    # in the worker, only ever go forwards, and both count from one zero.
    for earlier, later in zip(samples, samples[1:]):
        for key in ("timer", "uptime", "os_clock"):
            if not later["reading"][key] > earlier["reading"][key]:
                wrong.append(f"{key} went from {earlier['reading'][key]!r} in {earlier['target']} "
                             f"to {later['reading'][key]!r} in {later['target']}")
    # The two values are read a moment apart inside one chunk, so "the same
    # zero" means the same to well under a millisecond, not bit for bit.
    zeros = [s["reading"]["timer"] - s["reading"]["uptime"] for s in samples]
    if max(zeros) - min(zeros) > 0.001:
        wrong.append("the states count uptime from different timer readings: "
                     f"{min(zeros):.6f} to {max(zeros):.6f}")
    for sample in samples:
        reading = sample["reading"]
        if abs(reading["os_clock"] - reading["uptime"]) > 0.05:
            wrong.append(f"{sample['target']}: os.clock() {reading['os_clock']!r} is not "
                         f"uptime {reading['uptime']!r}")

    # It advances at the real rate: across the measurement window the
    # console's elapsed time must fit between this host's two brackets.
    first, last = samples[0], samples[-1]
    elapsed = last["reading"]["uptime"] - first["reading"]["uptime"]
    least, most = last["before"] - first["after"], last["after"] - first["before"]
    slack = 0.02 * most + 0.02
    if not least - slack <= elapsed <= most + slack:
        wrong.append(f"uptime advanced {elapsed:.3f}s while {least:.3f}s to {most:.3f}s passed here")

    # The wall clock is the real one, and every state agrees on it.
    for sample in samples:
        reading, target = sample["reading"], sample["target"]
        low = sample["host_before"] + guest_offset - WALL_TOLERANCE_SECONDS
        high = sample["host_after"] + guest_offset + WALL_TOLERANCE_SECONDS
        if not low <= reading["wall"] <= high:
            wrong.append(f"{target}: wall clock is {reading['wall'] - sample['host_before'] - guest_offset:+.1f}s "
                         "from this host's")
        if reading["os_time"] - int(reading["wall"]) not in (0, 1):
            wrong.append(f"{target}: os.time() {reading['os_time']!r} is not the wall clock "
                         f"{reading['wall']!r}")
        expected = time.strftime("%Y-%m-%d %H:%M:%S", time.gmtime(reading["os_time"]))
        if reading["os_date"] != expected:
            wrong.append(f"{target}: os.date() gave {reading['os_date']!r} for {expected!r}")
    epochs = [s["reading"]["wall"] - s["reading"]["uptime"] for s in samples]
    if max(epochs) - min(epochs) > 0.001:
        wrong.append("the states disagree on the wall time at uptime zero: "
                     f"{min(epochs):.3f} to {max(epochs):.3f}")
    return wrong


def check_timekeeping(host: str, root: Path) -> list[str]:
    """Prove the clocks on the running image, from outside it.

    The monotonic clock must be one timeline across main and the worker and
    advance at the real rate; the wall clock, and Lua's own clock functions
    on top of it, must give this host's time in both.
    """
    guest_offset = float(json.loads((root / "Config.json").read_text())
                         .get("system_time_offset", 0))
    samples = []
    with LauncherClient(host, timeout=15) as rpc:
        def read(target: str) -> None:
            before, host_before = time.monotonic(), time.time()
            try:
                reading = rpc.eval(CLOCK_CHUNK, target=target, timeout=10)
            except (RpcError, RpcTransportError) as exc:
                raise TestFailure(f"{target}: clock reading did not answer: {exc}") from exc
            samples.append({"target": target, "reading": reading,
                            "before": before, "after": time.monotonic(),
                            "host_before": host_before, "host_after": time.time()})
        for target in ("worker", "main", "worker", "main"):
            read(target)
        # A measurement window, not a readiness wait: the rate check needs
        # real time to have passed between the first and last readings.
        time.sleep(CLOCK_WINDOW_SECONDS)
        for target in ("worker", "main"):
            read(target)
    wrong = clock_failures(samples, guest_offset)
    if wrong:
        raise TestFailure("timekeeping: " + "; ".join(wrong))
    return ["main+worker: one monotonic timeline, advancing at the real rate",
            "main+worker: wall clock, os.time(), os.date() and os.clock() agree with this host"]


def check_missing_module(host: str) -> list[str]:
    """A module that does not exist must be an error, in every state.

    Untouched, requiring one searches libc paths that name no mount, and on
    Gravity Circuit that aborts the title. If it still does, this request is
    the last one the image answers.
    """
    chunk = ('local ok, why = pcall(require, "no.such.module.' + secrets.token_hex(4) + '")\n'
             'return {ok = ok, why = tostring(why):sub(1, 80), path = package.path, '
             'cpath = package.cpath}')
    with LauncherClient(host, timeout=20) as rpc:
        for target in ("worker", "main"):
            try:
                answer = rpc.eval(chunk, target=target, timeout=10)
            except (RpcError, RpcTransportError) as exc:
                raise TestFailure(f"{target}: requiring a missing module did not return: {exc}") from exc
            if (not isinstance(answer, dict) or answer.get("ok") is not False
                    or "not found" not in str(answer.get("why"))
                    or answer.get("path") != "" or answer.get("cpath") != ""):
                raise TestFailure(f"{target}: requiring a missing module answered {answer!r}")
        # And the image is still there afterwards.
        if rpc.eval("return 1", target="main", timeout=10) != 1:
            raise TestFailure("main did not answer after a missing module was required")
    return ["main+worker: a missing module is an ordinary error, and the title survives it"]


def check_log_follow(host: str) -> list[str]:
    """The log as it is pushed, end to end: a state logs, a follower reads.

    Offline tests pin each half of this - what a publisher does, what the
    server writes - but not the join between them, which is love.thread
    channels crossing Lua states on a real title. Here a line is written in
    main and one in the worker, and both must arrive, unasked for, on a
    connection that subscribed. Then the main thread is held up on purpose
    and the worker logs again: that line must arrive WHILE main is still
    stuck, because the path does not go through main.
    """
    token = secrets.token_hex(6)
    with LauncherClient(host, timeout=30) as rpc:
        # Where the server's request journal stands, to prove at the end
        # that following asked for nothing.
        requests_before = rpc.ping()["seq"]
        opening = rpc.subscribe_logs()
        if not isinstance(opening, dict) or "lines" not in opening:
            raise TestFailure(f"log.subscribe answered {opening!r}")
        if not opening["lines"]:
            raise TestFailure("the launcher is holding no log lines at all")
        after = opening["last"]

        # Written in main, which owns the console.
        rpc.eval(f'require("launcher.log").info("APP", "follow {token} main")',
                 target="main", timeout=10)
        # Written in the worker that serves this connection.
        rpc.eval(f'require("launcher.log").info("RPC", "follow {token} worker")')

        want = {f"follow {token} main", f"follow {token} worker"}
        seen: list[str] = []
        deadline = time.time() + 30
        while want and time.time() < deadline:
            batch = rpc.next_log(wait=5.0)
            if batch is None:
                continue
            if batch["first"] > after + 1:
                raise TestFailure(
                    f"a gap opened while following: had {after}, got {batch['first']}")
            after = max(after, batch["last"])
            for line in batch["lines"]:
                seen.append(line)
                want = {text for text in want if text not in line}
        if want:
            raise TestFailure(f"these lines never arrived: {sorted(want)}; "
                              f"what did: {seen[-5:]}")

        # Now with the main thread stuck. Another connection has it log a
        # line and then sleep; while it sleeps it draws nothing and drains
        # nothing, which is what a long payload or a wedged native call
        # looks like. Both that line and one the worker logs meanwhile must
        # arrive before main comes back.
        held_up: dict = {}

        def hold_main() -> None:
            try:
                with LauncherClient(host, timeout=40) as other:
                    held_up["woke"] = other.eval(
                        f'require("launcher.log").info("APP", "follow {token} busy main") '
                        'love.timer.sleep(6) return "woke"', target="main", timeout=30)
            except (RpcError, RpcTransportError) as exc:
                held_up["error"] = exc

        sleeper = threading.Thread(target=hold_main, daemon=True)
        sleeper.start()
        time.sleep(1.0)
        rpc.eval(f'require("launcher.log").info("RPC", "follow {token} wedged")')
        awaited = {f"follow {token} busy main", f"follow {token} wedged"}
        deadline = time.time() + 4
        while awaited and time.time() < deadline:
            batch = rpc.next_log(wait=1.0)
            if batch is None:
                continue
            after = max(after, batch["last"])
            for line in batch["lines"]:
                awaited = {text for text in awaited if text not in line}
        still_stuck = sleeper.is_alive()
        sleeper.join(timeout=40)
        if held_up.get("woke") != "woke":
            raise TestFailure(f"holding the main thread up did not work: {held_up!r}")
        if awaited:
            raise TestFailure(f"not pushed while main was stuck: {sorted(awaited)}")
        if not still_stuck:
            raise TestFailure("main was no longer stuck when the worker's line arrived; "
                              "this run proved nothing about the wedge")

        # Nothing was asked for in between: every line above arrived because
        # the launcher wrote it. The server's journal lists every request it
        # has had since this began, and they are exactly the ones made here:
        # one subscription, the four evals, and this question.
        asked = sorted(entry["method"] for entry in rpc.journal(requests_before))
        if asked != sorted(["log.subscribe", "eval", "eval", "eval", "eval", "journal"]):
            raise TestFailure(f"following made requests of its own: {asked}")

        stopped = rpc.unsubscribe_logs()
        if stopped.get("following") is not False or stopped.get("was_following") is not True:
            raise TestFailure(f"log.unsubscribe answered {stopped!r}")
        rpc.eval(f'require("launcher.log").info("APP", "after {token}")',
                 target="main", timeout=10)
        if rpc.next_log(wait=2.0) is not None:
            raise TestFailure("the launcher kept pushing after log.unsubscribe")

        # One look without following, from the same connection.
        tail = rpc.tail_logs(after)
        if not any(f"after {token}" in line for line in tail["lines"]):
            raise TestFailure(f"log.tail did not have the line written after it: {tail!r}")

        # A follower that has gone must be found, and one that is there must
        # not be taken for one. Two followers, both asking to be checked on
        # every second: one answers (the library's background follower), the
        # other is a bare socket that reads what it is sent and says nothing,
        # which is all a vanished client's network stack does.
        clients_before = rpc.ping()["clients"]
        answering = LogFollower(host, keepalive=1).start()
        started = time.time()
        ghost_end = None
        with socket.create_connection((host, DEFAULT_PORT), timeout=20) as ghost:
            request = json.dumps({"jsonrpc": "2.0", "id": 1, "method": "log.subscribe",
                                  "params": {"keepalive": 1}}).encode()
            ghost.sendall(OPENER + frame(request))
            pending = b""
            try:
                while ghost_end is None:
                    chunk = ghost.recv(65536)
                    if not chunk:
                        break
                    pending += chunk
                    while len(pending) >= 4:
                        size = int.from_bytes(pending[:4], "little")
                        if len(pending) < 4 + size:
                            break
                        message = json.loads(pending[4:4 + size])
                        pending = pending[4 + size:]
                        ghost_end = (message.get("params") or {}).get("end") or ghost_end
                # After its reason, the connection is closed from the console.
                closed = ghost_end is not None and ghost.recv(65536) == b""
            except OSError as exc:
                raise TestFailure(f"a silent follower was never dropped: {exc}") from exc
        took = time.time() - started
        if not (ghost_end or "").startswith("nothing heard from this follower"):
            raise TestFailure(f"a silent follower was ended with {ghost_end!r}")
        if not closed:
            raise TestFailure("a silent follower was told why but not closed")
        # Two missed keepalives of 1 s and the margin: 7 s, by the console's clock.
        if not 5.0 <= took <= 15.0:
            raise TestFailure(f"a silent follower was dropped after {took:.1f} s, not about 7")
        if not answering.alive or answering.error:
            raise TestFailure(f"a follower that answers was dropped too: {answering.error!r}")
        # And one that hangs up is gone at once: its slot is free again
        # without waiting for any timeout.
        answering.stop()
        deadline = time.time() + 3
        while rpc.ping()["clients"] != clients_before and time.time() < deadline:
            time.sleep(0.1)
        if rpc.ping()["clients"] != clients_before:
            raise TestFailure("a follower that closed its connection still holds a client slot")
    return ["main+worker: log lines are pushed to a follower as they are written, "
            "unasked for, and stop when it unsubscribes",
            "main+worker: lines logged while the main thread is stuck (by main before it "
            "blocked, by the worker meanwhile) reach the follower before main comes back",
            f"followers: one that says nothing is told so and dropped ({took:.1f} s at a 1 s "
            "keepalive), one that answers is kept, one that hangs up frees its slot at once"]


def find_cli() -> Path | None:
    """The `loverce` binary to exercise: $LOVERCE, a local release build, or PATH."""
    named = os.environ.get("LOVERCE")
    if named:
        return Path(named)
    built = ROOT / "src" / "rust" / "target" / "release" / "loverce"
    if built.is_file():
        return built
    found = shutil.which("loverce")
    return Path(found) if found else None


def check_cli(host: str, cli: Path) -> list[str]:
    """Drive the Rust command-line client against the running image.

    Every answer is compared with what the Python client gets for the same
    question, so the two implementations of the protocol are held to each
    other on a live server and not only on shared vectors.
    """
    def loverce(*args: str, expect: int = 0) -> subprocess.CompletedProcess:
        try:
            done = subprocess.run([str(cli), *args], capture_output=True, text=True, timeout=90)
        except (OSError, subprocess.TimeoutExpired) as exc:
            raise TestFailure(f"loverce {args[0]} did not run: {exc}") from exc
        if done.returncode != expect:
            raise TestFailure(f"loverce {' '.join(args)[:120]}: exit {done.returncode}, "
                              f"expected {expect}: {done.stderr.strip()[:300]}")
        return done

    def same(what: str, got, want) -> None:
        if got != want:
            raise TestFailure(f"loverce {what}: got {got!r}, the Python client got {want!r}")

    manifest = (ROOT / "payloads" / "manifest.lua").read_text()
    with LauncherClient(host, timeout=30) as rpc:
        attest = rpc.attest()
        table = rpc.eval('return {n=7, s="x", l={1,2}}')
        state = rpc.eval("return __LAUNCHER.state", target="main", timeout=10)
        listing = rpc.payload(manifest, [])

    status = json.loads(loverce("status", host, "--json").stdout)
    same("status build", status["attest"].get("build"), attest.get("build"))
    same("status sdk", status["attest"].get("sdk"), attest.get("sdk"))
    same("status protocol", status["ping"].get("protocol"), "JSONRPC/1")
    human = loverce("status", host).stdout
    if f"build     {attest.get('build')}" not in human:
        raise TestFailure("loverce status does not show the build")

    same("run", loverce("run", host, "return 21*2").stdout, "42\n")
    same("run table", json.loads(loverce("run", host, 'return {n=7, s="x", l={1,2}}').stdout), table)
    same("run --on main", loverce("run", host, "--on", "main", "return __LAUNCHER.state").stdout,
         str(state) + "\n")
    same("run --payload",
         loverce("run", host, "--payload", str(ROOT / "payloads" / "manifest.lua")).stdout.rstrip("\n"),
         str(listing).rstrip("\n"))

    timed = loverce("run", host, "--time", "return 1")
    if timed.stdout != "1\n" or not re.search(r"console: \d+\.\d{3} ms", timed.stderr):
        raise TestFailure(f"loverce run --time reported no console-side duration: {timed.stderr!r}")
    failed = loverce("run", host, 'error("boom")', expect=1)
    if "rpc error 101 (runtime error)" not in failed.stderr or "traceback" not in failed.stderr:
        raise TestFailure(f"loverce did not report a runtime error as one: {failed.stderr!r}")

    # Staging: a module tree into the worker only, then required there.
    token = secrets.token_hex(6)
    with tempfile.TemporaryDirectory() as temp:
        tree = Path(temp) / f"clicheck_{token}"
        (tree / "inner").mkdir(parents=True)
        (tree / "init.lua").write_text(f'return {{token = "{token}"}}\n')
        (tree / "inner" / "leaf.lua").write_text(
            f'return {{token = require("clicheck_{token}").token .. "/leaf"}}\n')
        loverce("stage", host, str(tree), "--on", "worker")
    same("stage into worker",
         loverce("run", host, "--on", "worker",
                 f'return require("clicheck_{token}.inner.leaf").token').stdout,
         f"{token}/leaf\n")
    # Asked of the tables staging writes rather than by requiring it.
    same("stage stays out of main",
         loverce("run", host, "--on", "main",
                 f'return package.preload["clicheck_{token}"] == nil '
                 f'and package.loaded["clicheck_{token}"] == nil').stdout,
         "true\n")

    # A payload that is a directory: its main.lua runs, and requires a
    # module that travelled with it. Both clients stage and run it.
    with tempfile.TemporaryDirectory() as temp:
        name = f"clipay_{token}"
        payload = Path(temp) / name
        (payload / "lib").mkdir(parents=True)
        (payload / "lib" / "answer.lua").write_text("return {value = 41}\n")
        (payload / "main.lua").write_text(
            f'return {{payload = "{name}", summary = "directory payload check",\n'
            f'  run = function(ctx, args) return require("{name}.lib.answer").value + #args end}}\n')
        with LauncherClient(host, timeout=30) as rpc:
            want = rpc.run_payload(payload, ["one"])
        ran = loverce("run", host, "--payload", str(payload), "one")
        if want != 42:
            raise TestFailure(f"a directory payload answered {want!r} to the Python client")
        same("run --payload <directory>", ran.stdout, "42\n")
        if f"staged {name}.lib.answer" not in ran.stderr:
            raise TestFailure("loverce did not report the module it staged for the payload")
        refused = loverce("run", host, "--payload", str(payload / "lib"), expect=1)
        if "not a payload" not in refused.stderr:
            raise TestFailure("loverce ran a directory that has no main.lua")

    # The account survey: loverce loads its own console side into the
    # launcher, identifies the image and asks the account service. It then
    # refuses rather than guesses: this emulator profile has no second
    # account and reports no save as locked.
    listed = subprocess.run([str(cli), "slots", host], capture_output=True, text=True, timeout=120)
    if "title " not in listed.stdout or "launcher.save_install" not in listed.stdout:
        raise TestFailure(f"loverce slots did not survey the title: "
                          f"{(listed.stdout + listed.stderr).strip()[:300]}")
    # Asked again in the same title session, nothing is loaded twice.
    again = subprocess.run([str(cli), "slots", host], capture_output=True, text=True, timeout=120)
    if "title " not in again.stdout or "loading the console side" in again.stdout:
        raise TestFailure(f"loverce slots reloaded its console side: {again.stdout.strip()[:300]}")

    # The log: one look, and following. Following is a process that stays,
    # so it is started, given a line to print, and stopped.
    marker = f"cli follow {token}"
    once = loverce("logs", host, "--once", "--numbers")
    numbered = [line for line in once.stdout.splitlines() if re.match(r"\s*\d+  ", line)]
    if not numbered or len(numbered) != len(once.stdout.splitlines()):
        raise TestFailure(f"loverce logs --once --numbers printed {once.stdout[:200]!r}")
    follower = subprocess.Popen([str(cli), "logs", host], stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE, text=True)
    try:
        got: list[str] = []
        reader = threading.Thread(
            target=lambda: got.extend(iter(follower.stdout.readline, "")), daemon=True)
        reader.start()
        # Wait for what the launcher already held, so the marker below can
        # only have arrived by being pushed.
        deadline = time.time() + 20
        while not got and time.time() < deadline:
            time.sleep(0.1)
        if not got:
            raise TestFailure("loverce logs printed nothing of what the launcher holds")
        with LauncherClient(host, timeout=30) as rpc:
            rpc.eval(f'require("launcher.log").info("APP", "{marker}")',
                     target="main", timeout=10)
        deadline = time.time() + 20
        while not any(marker in line for line in got) and time.time() < deadline:
            time.sleep(0.1)
        if not any(marker in line for line in got):
            raise TestFailure(f"loverce logs did not print a line written while it followed; "
                              f"last: {got[-3:]}")
        if follower.poll() is not None:
            raise TestFailure(f"loverce logs stopped following: exit {follower.returncode}")
    finally:
        follower.kill()
        follower.wait(timeout=10)

    # Nothing listening is a transport error, with its own exit code.
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        unused = probe.getsockname()[1]
    refused = loverce("status", host, "-p", str(unused), "-t", "3", expect=2)
    if "transport error (request NOT re-sent)" not in refused.stderr:
        raise TestFailure("loverce did not report a refused connection as a transport error")
    return ["loverce: status, run (worker, main, payload file and directory, --time, errors), "
            "stage, logs (once and following) and the account survey work, and agree with "
            "the Python client"]


def check_rpc_protocol(host: str, mode: str) -> list[str]:
    with LauncherClient(host, timeout=25) as rpc:
        actual_mode = rpc.ping().get("host") if mode == "either" else mode
        if actual_mode not in ("main", "worker"):
            raise TestFailure("RPC quota probe has no serving VM")
        for method, params, code in (("unknown_integration_method", {}, -32601),):
            try:
                rpc.call(method, params)
            except RpcError as exc:
                if exc.code != code:
                    raise TestFailure(f"unexpected RPC error code for {method}: {exc.code}") from exc
            else:
                raise TestFailure("unknown RPC method was accepted")
        for chunk, target, code in (("return (", "host", 100),
                                    ("return 1", "invalid", -32602)):
            try:
                rpc.eval(chunk, target=target)
            except RpcError as exc:
                if exc.code != code:
                    raise TestFailure(f"wrong RPC error code: {exc.code}, expected {code}") from exc
            else:
                raise TestFailure(f"RPC did not reject invalid {target} request")
        # A finite loop is deliberate: if the quota implementation fails,
        # this terminates rather than leaving an infinite guest-side eval.
        try:
            rpc.eval("local x=0 for i=1,20000 do x=x+i end return x",
                     quota=100, target=actual_mode)
        except RpcError as exc:
            if exc.code != 102:
                raise TestFailure(f"RPC instruction budget returned {exc.code}, not 102") from exc
        else:
            raise TestFailure("RPC did not enforce an instruction budget")
        loaded = rpc.load("launcher_integration_loaded", "return {answer=42}")
        if loaded.get("loaded") != "launcher_integration_loaded":
            raise TestFailure("RPC load did not register a module")
        if rpc.eval('return require("launcher_integration_loaded").answer',
                    target="host") != 42:
            raise TestFailure("RPC loaded module could not be required")
        staged = rpc.stage_module("launcher_integration_staged", "return {answer=43}",
                                  target="main")
        if staged != "launcher_integration_staged" or rpc.eval(
                'return require("launcher_integration_staged").answer',
                target="main", timeout=10) != 43:
            raise TestFailure("main-thread module stage did not run")
        journal = rpc.journal()
        if not any(row.get("method") == "load" for row in journal):
            raise TestFailure("RPC request journal did not record module load")
    return ["RPC protocol: error taxonomy, finite quota, module load/stage, journal"]


def check_rpc_pipeline(host: str) -> list[str]:
    def recv_exact(sock: socket.socket, length: int) -> bytes:
        parts = []
        while length:
            piece = sock.recv(length)
            if not piece:
                raise TestFailure("RPC pipelined connection closed early")
            parts.append(piece)
            length -= len(piece)
        return b"".join(parts)

    payloads = [json.dumps({"jsonrpc": "2.0", "id": i, "method": "ping"},
                           separators=(",", ":")).encode() for i in (701, 702)]
    with socket.create_connection((host, 9026), timeout=12) as sock:
        sock.settimeout(12)
        sock.sendall(OPENER + b"".join(frame(payload) for payload in payloads))
        replies = []
        for _ in payloads:
            size = int.from_bytes(recv_exact(sock, 4), "little")
            if size > 65536:
                raise TestFailure("RPC pipelined reply too large")
            replies.append(json.loads(recv_exact(sock, size)))
    if [reply.get("id") for reply in replies] != [701, 702] or any(
            reply.get("result", {}).get("protocol") != "JSONRPC/1" for reply in replies):
        raise TestFailure("RPC pipelined replies were missing, invalid or out of order")
    return ["RPC wire: opener, two pipelined frames and ordered replies"]


def check_ftp(host: str, staged: dict[str, bytes],
              probe_bytes: int = 16 * 1024, timing=None) -> list[str]:
    # Even the fast transfer crosses several 4096-byte SDK send/recv calls. Two live
    # sessions exercise concurrent control state, while RPC checks that the
    # upload reached main's filesystem rather than only an FTP cache.
    if probe_bytes < 4096 or probe_bytes > 1024 * 1024 or probe_bytes % 16:
        raise ValueError("FTP probe size must fit the upload cap and cross SDK chunks")
    previous = time.monotonic()

    def mark(name: str) -> None:
        nonlocal previous
        now = time.monotonic()
        if timing is not None:
            timing[name] = round(now - previous, 3)
        previous = now

    probe_name = "launcher_transport_check.txt"
    probe = b"0123456789abcdef" * (probe_bytes // 16)
    with ftplib.FTP(timeout=25) as ftp, ftplib.FTP(timeout=25) as peer:
        for client in (ftp, peer):
            client.connect(host, 5000)
            client.login("test", "")
            client.voidcmd("TYPE I")
        mark("two_control_sessions")
        if ftp.size("main.lua") != len(staged["main.lua"]):
            raise TestFailure("FTP SIZE disagreed with the archive")
        if "main.lua" not in ftp.nlst():
            raise TestFailure("FTP directory listing did not include launcher entry")
        mark("size_and_directory_listing")
        fetched = bytearray()
        ftp.retrbinary("RETR main.lua", fetched.extend)
        if bytes(fetched) != staged["main.lua"]:
            raise TestFailure("FTP returned different launcher source bytes")
        second = bytearray()
        peer.retrbinary("RETR conf.lua", second.extend)
        if bytes(second) != staged["conf.lua"]:
            raise TestFailure("second FTP session returned wrong source")
        mark("two_independent_passive_reads")
        try:
            ftp.sendcmd("SIZE ../../main.lua")
        except ftplib.error_perm:
            pass
        else:
            raise TestFailure("FTP accepted a traversing path")
        mark("path_traversal_refusal")
        try:
            ftp.storbinary("STOR " + probe_name, io.BytesIO(probe))
            mark("passive_store")
            echoed = bytearray()
            peer.retrbinary("RETR " + probe_name, echoed.extend)
            if bytes(echoed) != probe or ftp.size(probe_name) != len(probe):
                raise TestFailure("FTP transfer or SIZE differed")
            mark("peer_passive_readback_and_size")
            with LauncherClient(host, timeout=25) as rpc:
                observed = rpc.eval('local v=love.filesystem.getInfo("' + probe_name + '");'
                                    'return v and v.size', target="main", timeout=10)
                if observed != len(probe):
                    raise TestFailure("main VM cannot see FTP's completed upload")
            mark("main_vm_freshness")
        finally:
            ftp.delete(probe_name)
        mark("delete")
        with LauncherClient(host, timeout=25) as rpc:
            if rpc.eval('return love.filesystem.getInfo("' + probe_name + '") == nil',
                        target="main", timeout=10) is not True:
                raise TestFailure("FTP deletion was not visible to main VM")
        mark("main_vm_deletion_visibility")
    return [f"FTP: two sessions, listing/SIZE, traversal rejection, {probe_bytes // 1024} KiB passive transfer, cross-VM readback and delete"]


def check_rebind(process: subprocess.Popen, root: Path, case: dict,
                 identity: str, build_id: str, staged: dict[str, bytes],
                 logs: tuple[Path, ...]) -> list[str]:
    with LauncherClient(case["rpc_host"], timeout=15) as rpc:
        try:
            rpc.eval("love.focus(false);love.focus(true);return true",
                     target="main", timeout=10)
        except RpcTransportError:
            # The request is NOT retried: it may have triggered the rebind
            # before its reply could cross the socket being closed.
            pass
    deadline = time.monotonic() + 40
    marker = "rebinding after sleep/wake or focus resume"
    while time.monotonic() < deadline:
        _check_host_fatal(*logs)
        if process.poll() is not None:
            raise TestFailure("emulator stopped during focus-triggered rebind")
        save_logs = [within(root, rel) / identity / "launcher_log.txt"
                     for rel in case["save_relatives"]]
        if any(marker in _log_text(p) for p in save_logs):
            break
        time.sleep(0.3)
    else:
        raise TestFailure("focus notification produced no observable rebind")
    wait_for_rpc(process, case["rpc_host"], build_id, case["profile"],
                 case["game"], time.monotonic() + 45, logs=logs,
                 expected_mode=case["rpc_mode"], expected_ftp_mode=case["ftp_mode"],
                 wait_serving=True)
    with ftplib.FTP(timeout=20) as ftp:
        ftp.connect(case["rpc_host"], 5000)
        ftp.login("test", "")
        fetched = bytearray()
        ftp.retrbinary("RETR main.lua", fetched.extend)
        if bytes(fetched) != staged["main.lua"]:
            raise TestFailure("FTP failed to read archive source after rebind")
    return ["focus/wake: observed rebind and recovered RPC/FTP endpoints"]


def emulator_window(timeout: int = 30) -> str | None:
    """The emulator's visible X window id, once it exists."""
    try:
        out = subprocess.run(["xdotool", "search", "--sync", "--onlyvisible",
                              "--name", "Ryujinx"], capture_output=True, text=True,
                             timeout=timeout)
    except (OSError, subprocess.TimeoutExpired):
        return None
    ids = [w for w in out.stdout.split() if w.strip()]
    return ids[-1] if ids else None


PNG_END = b"IEND\xaeB`\x82"


def capture_screenshot(process: subprocess.Popen, root: Path) -> Path:
    """Have the emulator write its own screenshot of the guest framebuffer.

    The screenshot hotkey saves the presented guest frame under the clone's
    `screenshots/`: guest pixels at guest resolution, with no window chrome
    or scaling, and independent of how much of the window the X screen
    shows. Grabbing the X screen instead silently cut off whatever part of
    the window did not fit on it.

    This is evidence, not automatically a publishable screenshot: a person
    must inspect and redact it before copying it into tracked documentation.
    """
    if process.poll() is not None:
        raise TestFailure("cannot capture a stopped emulator")
    if not shutil.which("xdotool"):
        raise TestFailure("xdotool is required to press the screenshot hotkey; "
                          "run inside .#emulator")
    hotkey = json.loads((root / "Config.json").read_text()).get("hotkeys", {}).get("screenshot")
    if not hotkey or hotkey == "Unbound":
        raise TestFailure("clone config binds no screenshot hotkey")
    window = emulator_window()
    if window is None:
        raise TestFailure("no visible emulator window to send the screenshot hotkey to")
    shots = root / "screenshots"
    before = set(shots.glob("*.png"))
    quiet = {"stdout": subprocess.DEVNULL, "stderr": subprocess.DEVNULL}
    deadline = time.monotonic() + 30
    saved = None
    while saved is None and time.monotonic() < deadline:
        if process.poll() is not None:
            raise TestFailure("emulator exited while taking its screenshot")
        # The hotkey is edge-triggered and polled once per frame, so the key
        # is held across a few frames rather than tapped.
        subprocess.run(["xdotool", "windowfocus", window], **quiet)
        subprocess.run(["xdotool", "keydown", _xkey(hotkey)], **quiet)
        time.sleep(0.3)
        subprocess.run(["xdotool", "keyup", _xkey(hotkey)], **quiet)
        wait = time.monotonic() + 3
        while saved is None and time.monotonic() < wait:
            fresh = [f for f in shots.glob("*.png") if f not in before
                     and f.read_bytes().endswith(PNG_END)]
            saved = fresh[0] if fresh else None
            if saved is None:
                time.sleep(0.1)
    if saved is None:
        raise TestFailure("emulator wrote no screenshot after its hotkey was pressed")
    output = root / "launcher-screen-private.png"
    shutil.copyfile(saved, output)
    return output


# Chord names to the clone Config.json keyboard mapping that holds them. The
# launcher's chords are stick directions. The buttons are here as the
# negative control: held at boot, they must NOT give the title to the game.
CHORD_KEY_PATH = {
    "ls_down": ("left_joycon_stick", "stick_down"), "ls_up": ("left_joycon_stick", "stick_up"),
    "ls_left": ("left_joycon_stick", "stick_left"),
    "ls_right": ("left_joycon_stick", "stick_right"),
    "rs_down": ("right_joycon_stick", "stick_down"), "rs_up": ("right_joycon_stick", "stick_up"),
    "rs_left": ("right_joycon_stick", "stick_left"),
    "rs_right": ("right_joycon_stick", "stick_right"),
    "zl": ("left_joycon", "button_zl"), "zr": ("right_joycon", "button_zr"),
    "l": ("left_joycon", "button_l"), "r": ("right_joycon", "button_r"),
    "a": ("right_joycon", "button_a"), "b": ("right_joycon", "button_b"),
    "x": ("right_joycon", "button_x"), "y": ("right_joycon", "button_y"),
}


def _xkey(name: str) -> str:
    """A Ryujinx key name as an xdotool keysym. Function keys keep their
    case (`F8`); letters and the other named keys are lower case."""
    return name if re.fullmatch(r"F\d+", name) else name.lower()


def enable_keyboard_player(root: Path, chord: list[str]) -> list[str]:
    """Turn the clone's keyboard player on and return the xdotool keys that
    hold the chord. The emulator is never named by the profile and the clone
    is disposable, so configuring its input here touches nothing durable."""
    config = root / "Config.json"
    data = json.loads(config.read_text())
    data["enable_keyboard"] = True
    data["disable_input_when_out_of_focus"] = False
    players = data.get("input_config") or []
    keyboard = next((p for p in players if p.get("backend") == "WindowKeyboard"), None)
    if keyboard is None:
        raise TestFailure("clone has no WindowKeyboard player to hold a chord with")
    keys = []
    for name in chord:
        group, field = CHORD_KEY_PATH[name]
        mapped = keyboard.get(group, {}).get(field)
        if not mapped or mapped == "Unbound":
            raise TestFailure(f"keyboard player does not bind {name}")
        keys.append(_xkey(mapped))
    config.write_text(json.dumps(data, indent=2) + "\n")
    return keys


class ChordHolder:
    """Hold a keyboard chord down on the emulator window for the boot window.

    Xvfb has no window manager, so the window is given input focus directly
    (xdotool windowfocus) and the keys are injected with XTEST to the focused
    window, re-asserted periodically in case the guest debounces.
    """

    def __init__(self, keys: list[str]) -> None:
        self.keys = keys
        self._stop = threading.Event()
        self._thread = threading.Thread(target=self._run, daemon=True)
        self.held = False

    def _run(self) -> None:
        deadline = time.monotonic() + 60
        wid = None
        while not self._stop.is_set() and time.monotonic() < deadline:
            wid = wid or emulator_window()
            if wid:
                subprocess.run(["xdotool", "windowfocus", wid],
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                for key in self.keys:
                    subprocess.run(["xdotool", "keydown", key],
                                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                self.held = True
            self._stop.wait(0.25)
        for key in self.keys:
            subprocess.run(["xdotool", "keyup", key],
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    def __enter__(self) -> "ChordHolder":
        if not shutil.which("xdotool"):
            raise TestFailure("xdotool is required to hold a chord; run inside .#emulator")
        self._thread.start()
        return self

    def __exit__(self, *_exc) -> None:
        self._stop.set()
        self._thread.join(timeout=10)


def _stop(process: subprocess.Popen) -> None:
    if process.poll() is not None:
        return
    process.terminate()
    try:
        process.wait(timeout=12)
    except subprocess.TimeoutExpired:
        # Only the Popen object we own, never an externally supplied PID.
        process.kill()
        process.wait(timeout=5)


@contextlib.contextmanager
def private_display(size: str = "1280x720x24"):
    """A virtual X display that exists for this run only.

    Xvfb picks a free display number itself and writes it once it is ready
    to serve, so there is nothing to guess and nothing to wait for.
    """
    xvfb = shutil.which("Xvfb")
    if not xvfb:
        raise TestFailure("--headless needs Xvfb; run inside .#emulator")
    read_fd, write_fd = os.pipe()
    server = subprocess.Popen([xvfb, "-displayfd", str(write_fd), "-screen", "0", size,
                               "-nolisten", "tcp"], pass_fds=(write_fd,),
                              stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    os.close(write_fd)
    previous = os.environ.get("DISPLAY")
    try:
        with os.fdopen(read_fd) as ready:
            number = ready.readline().strip()
        if not number:
            raise TestFailure("Xvfb did not start a display")
        os.environ["DISPLAY"] = ":" + number
        yield os.environ["DISPLAY"]
    finally:
        if previous is None:
            os.environ.pop("DISPLAY", None)
        else:
            os.environ["DISPLAY"] = previous
        server.terminate()
        try:
            server.wait(timeout=10)
        except subprocess.TimeoutExpired:
            server.kill()


def run_case(data: dict, label: str, timeout: int = 150,
             deep_account: bool = False, rebind: bool = False,
             stress_io: bool = False, screenshot: bool = False,
             account_control: bool = False, passthrough: list[str] | None = None,
             hold: float | None = None) -> Path:
    case = data["cases"][label]
    game = games.get(case["game"])
    data["runs"].mkdir(parents=True, exist_ok=True)
    root = data["runs"] / (label + "-" + time.strftime("%Y%m%dT%H%M%S")
                           + "-" + secrets.token_hex(4))
    run_start = time.monotonic()
    # Clone rather than mutate the private provisioned profile. cp --reflink
    # avoids duplicating large firmware/title stores on supporting filesystems.
    subprocess.run(["cp", "-a", "--reflink=auto", "--", str(case["template"]), str(root)],
                   check=True)
    log = root / "emulator-test.log"
    guest_log = within(root, case["emulator_log_relative"])
    # The clone may contain previous emulator logs from the seed. A stale
    # title line must never be accepted as evidence for this run. Some
    # emulators assign a new timestamped log name on each start.
    if guest_log.is_dir():
        for old in guest_log.iterdir():
            if old.is_file() and old.suffix in (".log", ".txt"):
                old.unlink()
    else:
        guest_log.unlink(missing_ok=True)
    verdict = {"case": label, "game": case["game"], "title_label": case["title_label"],
               "image_sha256": _sha256(case["image"]), "checks": [], "status": "incomplete",
               "timings_seconds": {}, "probe_seconds": {}, "ftp_seconds": {},
               "rpc_seconds": {}}
    previous_step = run_start

    def mark(name: str) -> None:
        nonlocal previous_step
        now = time.monotonic()
        verdict["timings_seconds"][name] = round(now - previous_step, 3)
        previous_step = now

    mark("profile_clone_and_image_hash")
    process = None
    try:
        if verdict["image_sha256"] != case["image_sha256"]:
            raise TestFailure("user-supplied title image does not match the pinned SHA-256")
        # Every check below asks "whoever answers on this port". If something
        # already does - an emulator left over from an interrupted run - it
        # would be tested in place of the instance started here.
        for port in (9026, 5000):
            try:
                socket.create_connection((case["rpc_host"], port), timeout=2).close()
            except OSError:
                continue
            raise TestFailure(f"something is already listening on {case['rpc_host']}:{port}; "
                              "stop it before testing")
        # Vanilla control: prove that this emulator/profile loads the title
        # without the launcher before attributing a negative to our code.
        baseline = root / "baseline.log"
        env = os.environ.copy()
        env["XDG_SESSION_TYPE"] = "x11"
        with baseline.open("wb") as output:
            process = subprocess.Popen([str(data["executable"]), "--root-data-dir", str(root),
                                        str(case["image"])], stdout=output, stderr=subprocess.STDOUT,
                                       stdin=subprocess.DEVNULL, env=env, start_new_session=True)
        wait_for_log(process, guest_log, game.app_id, case["title_label"],
                     time.monotonic() + timeout, fallback_log=baseline)
        mark("vanilla_title_load")
        # Title loading alone is not readiness. The operator pins a known
        # guest-side positive event from an untouched run of THIS patch.
        wait_for_baseline_ready(process, guest_log, baseline,
                                case["baseline_ready_pattern"], time.monotonic() + timeout)
        _stop(process)
        process = None
        _check_host_fatal(baseline, guest_log)
        mark("vanilla_ready_event_and_shutdown")
        verdict["checks"].append("vanilla title reached its independent readiness event")
        if guest_log.is_dir():
            for old in guest_log.iterdir():
                if old.is_file() and old.suffix in (".log", ".txt"):
                    old.unlink()
        elif guest_log != baseline:
            guest_log.unlink(missing_ok=True)

        archive = root / "launcher-test.zip"
        with (root / "build-test.log").open("w") as output:
            subprocess.run([sys.executable, str(ROOT / "build" / "build.py"), "--game", game.id,
                            "--out", str(archive)], cwd=ROOT, stdout=output,
                           stderr=subprocess.STDOUT, check=True, timeout=180)
        build_id = build.fingerprint(build.collect(game))[0]
        verdict["build"] = build_id
        mark("archive_build_and_offline_suites")
        for relative in case["save_relatives"]:
            staged = stage_archive(archive, within(root, relative), game.identity)
        verdict["checks"].append("archive built and staged in every declared disposable save slot")
        mark("save_slot_staging")
        if passthrough is not None:
            # The launcher is installed, but a chord is held at boot: the
            # game must run and the launcher must not. What proves it is
            # what each of them leaves behind, not how long something took:
            # an earlier version of this check watched the RPC port for
            # eight seconds and passed while the launcher was still booting.
            keys = enable_keyboard_player(root, passthrough)
            slots = [within(root, relative) for relative in case["save_relatives"]]
            before = {slot: save_files(slot) for slot in slots}
            with log.open("wb") as output, ChordHolder(keys) as holder:
                process = subprocess.Popen([str(data["executable"]), "--root-data-dir",
                                            str(root), str(case["image"])], stdout=output,
                                           stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL,
                                           env=env, start_new_session=True)
                deadline = time.monotonic() + timeout
                wait_for_log(process, guest_log, game.app_id, case["title_label"],
                             deadline, fallback_log=log)
                wait_for_baseline_ready(process, guest_log, log,
                                        case["baseline_ready_pattern"], deadline)
                if not holder.held:
                    raise TestFailure("could not hold the passthrough chord on the emulator window")
                # The launcher serves within about ten seconds of the title
                # loading, in every recorded run. Watch for several times
                # that; the port must stay shut the whole time.
                until = time.monotonic() + PASSTHROUGH_WATCH_SECONDS
                while time.monotonic() < until:
                    if process.poll() is not None:
                        raise TestFailure("the title died while the chord was held")
                    answered = False
                    try:
                        with LauncherClient(case["rpc_host"], timeout=2) as rpc:
                            rpc.ping()
                        answered = True
                    except (OSError, RpcTransportError, RpcError):
                        time.sleep(1)
                    if answered:
                        raise TestFailure("the launcher's RPC answered: the chord did not "
                                          "keep the launcher from starting")
            verdict["checks"].append(
                "held " + "+".join(passthrough) + f": the launcher's RPC stayed shut for "
                f"{PASSTHROUGH_WATCH_SECONDS} s and the title kept running")
            # The launcher writes its log and its phase file into the save
            # on every boot, and a hand-over that failed writes why. Neither
            # may be there. And the game leaves files of its own.
            # What is on the screen, taken by the emulator from the guest's
            # own framebuffer. It stays in the private run directory.
            from PIL import Image  # only this check looks at pixels
            with Image.open(capture_screenshot(process, root)) as frame:
                is_launcher = has_launcher_separator(frame)
                drawn = drawn_fraction(frame)
            mark("emulator_screenshot_capture")
            launcher_traces, game_files = [], []
            for slot in slots:
                after = save_files(slot)
                for name in sorted(after):
                    if before[slot].get(name) == after[name]:
                        continue
                    (launcher_traces if Path(name).name.startswith("launcher_")
                     else game_files).append(name)
            if launcher_traces:
                detail = ""
                for slot in slots:
                    for trace in slot.rglob("launcher_log.txt"):
                        detail = trace.read_text(errors="replace").strip().splitlines()[0][:200]
                raise TestFailure(f"the launcher ran: it wrote {sorted(set(launcher_traces))}"
                                  + (f"; its log begins: {detail}" if detail else ""))
            emulator_text = (log.read_text(errors="replace")
                             + (guest_log.read_text(errors="replace") if guest_log.exists() else ""))
            if f"Tcp/{DEFAULT_PORT}" in emulator_text:
                raise TestFailure("the emulator saw the launcher bind its RPC port")
            verdict["checks"].append("the launcher left no trace: no log or phase file in the "
                                     "save, no listening socket")
            # With the launcher gone, the one thing left that can draw is
            # the game. So: a frame that is not the launcher's console and
            # is not blank.
            if is_launcher:
                raise TestFailure("the frame on screen is the launcher's console")
            if drawn < 0.005:
                raise TestFailure(f"the title is showing a blank frame ({drawn:.2%} of it drawn): "
                                  "nothing shows the game ran")
            verdict["checks"].append(
                f"the title is drawing a frame that is not the launcher's ({drawn:.0%} of it "
                "is not background); captured for manual review")
            # Not every game writes to its save at startup; where one does,
            # that is recorded too.
            verdict["passthrough_game_files"] = sorted(set(game_files))
            if game_files:
                verdict["checks"].append(
                    f"the game changed {len(set(game_files))} file(s) of its own in the save")
            mark("passthrough_game_takeover")
            verdict["status"] = "passed"
            return root
        with log.open("wb") as output:
            process = subprocess.Popen([str(data["executable"]), "--root-data-dir", str(root),
                                        str(case["image"])], stdout=output, stderr=subprocess.STDOUT,
                                       stdin=subprocess.DEVNULL, env=env, start_new_session=True)
        deadline = time.monotonic() + timeout
        wait_for_log(process, guest_log, game.app_id, case["title_label"],
                     deadline, fallback_log=log)
        verdict["checks"].append("emulator log confirms application and patch")
        mark("launcher_title_load")
        verdict["checks"].extend(wait_for_rpc(process, case["rpc_host"], build_id,
                                              case["profile"], game.id, deadline,
                                              logs=(log, guest_log),
                                              expected_mode=case["rpc_mode"],
                                              expected_ftp_mode=case["ftp_mode"],
                                              timing=verdict["rpc_seconds"]))
        mark("rpc_ready_and_attested")
        if hold is not None:
            # `serve`: the launcher is up and attested; leave it up for
            # whoever asked, and check nothing else.
            print(f"{label}: serving on {case['rpc_host']}:9026, build {build_id}"
                  + (f", for {hold:g}s" if hold else "; interrupt to stop"), flush=True)
            until = time.monotonic() + hold if hold else None
            while process.poll() is None and (until is None or time.monotonic() < until):
                time.sleep(0.5)
            if process.poll() is not None:
                raise TestFailure("the emulator exited while serving")
            verdict["status"] = "served"
            return root
        if account_control:
            if not PROFILE_FEATURES[case["profile"]]["accounts"]:
                raise TestFailure("this image has no account IPC capability to control")
            check_account_session_reuse(case["rpc_host"], verdict["checks"].append)
            mark("account_session_lifecycle_control")
        if screenshot:
            capture_screenshot(process, root)
            verdict["checks"].append("private emulator framebuffer captured for manual review")
            mark("emulator_screenshot_capture")
        check_live_probes(case["rpc_host"], case["profile"], case["rpc_mode"],
                          record=verdict["checks"].append, build_id=build_id,
                          timing=verdict["probe_seconds"].__setitem__)
        mark("native_and_savedata_probes")
        verdict["checks"].extend(check_timekeeping(case["rpc_host"], root))
        mark("timekeeping")
        verdict["checks"].extend(check_missing_module(case["rpc_host"]))
        mark("missing_module")
        verdict["checks"].extend(check_log_follow(case["rpc_host"]))
        mark("log_follow")
        cli = find_cli()
        if cli:
            verdict["checks"].extend(check_cli(case["rpc_host"], cli))
            mark("command_line_client")
        else:
            verdict["checks"].append("loverce: NOT exercised (no binary; build src/rust or set $LOVERCE)")
        verdict["checks"].extend(check_rpc_protocol(case["rpc_host"], case["rpc_mode"]))
        mark("rpc_protocol")
        verdict["checks"].extend(check_rpc_pipeline(case["rpc_host"]))
        mark("rpc_pipeline")
        verdict["checks"].extend(check_ftp(case["rpc_host"], staged,
                                            probe_bytes=128 * 1024 if stress_io else 16 * 1024,
                                            timing=verdict["ftp_seconds"]))
        mark("ftp_data_and_cross_vm")
        if rebind:
            verdict["checks"].extend(check_rebind(process, root, case, game.identity,
                                                    build_id, staged, (log, guest_log)))
            mark("focus_rebind")
            # The replacement workers must have inherited the same clock.
            verdict["checks"].extend(check_timekeeping(case["rpc_host"], root))
            mark("timekeeping_after_rebind")
            # And must be the ones the log is handed to now.
            verdict["checks"].extend(check_log_follow(case["rpc_host"]))
            mark("log_follow_after_rebind")
        if deep_account:
            # This path sends profile/save IPC. On some emulator HLE builds,
            # GetProfile never answers and main wedges; run it last, on a
            # disposable instance, so network verification is not hidden.
            for name in DEEP_ACCOUNT_FEATURES:
                with LauncherClient(case["rpc_host"], timeout=30) as rpc:
                    try:
                        result = rpc.eval(probe_chunk(name), target="main", timeout=25)
                    except (RpcError, RpcTransportError) as exc:
                        raise TestFailure(f"main/{name}: deep account IPC did not answer: {exc}") from exc
                required = PROFILE_FEATURES[case["profile"]][name]
                if not isinstance(result, dict) or result.get("ok") is not True or result.get("available") is not required:
                    raise TestFailure(f"main/{name}: deep account IPC disagrees with image: {result!r}")
                verdict["checks"].append(f"main/{name}: " +
                                         ("validated" if required else "correctly unavailable"))
            mark("deep_account_ipc")
        elif PROFILE_FEATURES[case["profile"]]["accounts"]:
            verdict["unexercised"] = list(DEEP_ACCOUNT_FEATURES)
        verdict["status"] = "passed"
    except Exception as exc:
        verdict["status"] = "failed"
        verdict["reason"] = str(exc)
        raise
    finally:
        if process:
            _stop(process)
        verdict["timings_seconds"]["total"] = round(time.monotonic() - run_start, 3)
        (root / "verdict.json").write_text(json.dumps(verdict, indent=2) + "\n")
    return root


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--profile", type=Path, required=True, help="private JSON profile")
    parser.add_argument("command", choices=("plan", "run", "run-all", "serve"),
                        help="plan: check the private inputs. run / run-all: test one case "
                             "or every case. serve: boot one case's launcher and leave it "
                             "up, for loverce or anything else to talk to")
    parser.add_argument("case", nargs="?", help="patch case for 'run' and 'serve'")
    parser.add_argument("--headless", action="store_true",
                        help="run on a private virtual display started for this run")
    parser.add_argument("--for", dest="hold", type=float, default=0, metavar="SECONDS",
                        help="serve: stop after this long instead of on interrupt")
    parser.add_argument("--timeout", type=int, default=150)
    parser.add_argument("--deep-account", action="store_true",
                        help="opt-in account profile/save IPC; may wedge emulator HLE")
    parser.add_argument("--rebind", action="store_true",
                        help="opt-in focus-triggered socket rebind and recovery")
    parser.add_argument("--stress-io", action="store_true",
                        help="use a 128 KiB FTP transfer instead of the 16 KiB default")
    parser.add_argument("--screenshot", action="store_true",
                        help="capture an untracked emulator screenshot for manual review")
    parser.add_argument("--account-control", action="store_true",
                        help="diagnose two identical acc:u0 count requests on fresh sessions")
    parser.add_argument("--passthrough", nargs="?", const="ls_down", metavar="CHORD",
                        help="hold a chord (default ls_down; e.g. rs_down or "
                             "ls_down+rs_down) at boot and assert the game runs and the "
                             "launcher does not")
    args = parser.parse_args()
    chord = None
    if args.passthrough is not None:
        chord = [p.strip().lower() for p in args.passthrough.split("+") if p.strip()]
        for name in chord:
            if name not in CHORD_KEY_PATH:
                parser.error(f"--passthrough: unknown button {name!r}")
    profile = load_profile(args.profile)
    if args.command == "plan":
        print("Private inputs checked; provisioned cases:", ", ".join(profile["cases"]))
        return 0
    if args.command in ("run", "serve") and args.case not in profile["cases"]:
        parser.error(f"{args.command} requires an existing case")
    # A terminated run still has an emulator and a display to take down.
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))
    with private_display() if args.headless else contextlib.nullcontext():
        if args.command == "serve":
            try:
                run_case(profile, args.case, timeout=args.timeout, hold=args.hold)
            except KeyboardInterrupt:
                pass
            print(f"{args.case}: stopped")
            return 0
        for label in ([args.case] if args.command == "run" else profile["cases"]):
            result = run_case(profile, label, timeout=args.timeout,
                              deep_account=args.deep_account, rebind=args.rebind,
                              stress_io=args.stress_io, screenshot=args.screenshot,
                              account_control=args.account_control, passthrough=chord)
            print(f"{label}: PASS (private evidence: {result})")
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (ValueError, TestFailure, subprocess.CalledProcessError, subprocess.TimeoutExpired,
            ftplib.Error, OSError) as exc:
        print(f"emulator test: {exc}", file=sys.stderr)
        raise SystemExit(1)
