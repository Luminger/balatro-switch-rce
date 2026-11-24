#!/usr/bin/env python3
"""Auto-rearming GC instrumentation supervisor for the Balatro launcher.

Each cycle:
  1. Wait for the launcher to come up (operator keeps relaunching).
  2. Verify baseline fingerprint/state.
  3. Install the in-memory instrumented draw (no savedata writes).
  4. Heartbeat __LAUNCHER_STATS() until the title dies, recording samples.
  5. Log a cycle summary and re-arm for the next launch.

Output: one cycle log per run under the evidence directory.
"""
import datetime
import socket
import sys
import time

sys.path.insert(0, "tools/balatro")
import rpc  # noqa: E402

HOST = "192.168.131.151"
PORT = 9026
PATCH = "/tmp/bl-ui-instrumented2.lua"


def utc() -> str:
    return datetime.datetime.now(datetime.timezone.utc).isoformat()


def call(payload: str, timeout: float = 10.0):
    return call_bytes(payload.encode(), timeout).decode("utf-8", "replace")


def call_bytes(payload: bytes, timeout: float = 10.0):
    return rpc.send(HOST, PORT, payload, timeout)


def wait_up(max_wait: float = 3600.0) -> str:
    deadline = time.time() + max_wait
    while time.time() < deadline:
        try:
            return call("return string.format('%s/%s',__LAUNCHER.log.build_id,__LAUNCHER.state)",
                        6.0).strip()
        except (OSError, ConnectionError, socket.timeout):
            time.sleep(3.0)
    raise TimeoutError("launcher did not come up")


def run_cycle(cycle: int, out_path: str) -> None:
    with open(out_path, "a", buffering=1) as fh:
        baseline = wait_up()
        fh.write(f"{utc()} cycle {cycle} UP baseline={baseline}\n")
        started = time.time()
        installed = False
        try:
            with open(PATCH, "rb") as pf:
                patch_bytes = pf.read()
            reply = call_bytes(patch_bytes, 20.0).decode("utf-8", "replace").strip()
            fh.write(f"{utc()} cycle {cycle} PATCH {reply}\n")
            installed = True
        except (OSError, ConnectionError, socket.timeout) as exc:
            fh.write(f"{utc()} cycle {cycle} PATCH-FAIL "
                     f"{type(exc).__name__}: {exc}\n")
            if not installed:
                return
        samples = 0
        while True:
            try:
                stats = call("return __LAUNCHER_STATS()", 10.0).strip()
                samples += 1
                fh.write(f"{utc()} cycle {cycle} alive {stats}\n")
            except (OSError, ConnectionError, socket.timeout) as exc:
                lived = time.time() - started
                fh.write(f"{utc()} cycle {cycle} DEAD after {samples} samples "
                         f"({lived:.1f}s alive) {type(exc).__name__}: {exc}\n")
                return
            time.sleep(2.0)


def main() -> int:
    evidence = sys.argv[1]
    for cycle in range(1, 1000):
        run_cycle(cycle, evidence)
        time.sleep(3.0)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
