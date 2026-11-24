#!/usr/bin/env python3
"""Heartbeat for the instrumented Balatro launcher instance.

Polls __LAUNCHER_STATS() over RPC every interval seconds and appends each sample
to the log with a local timestamp. When the title dies, records the final
error and exits, preserving time-of-death and the last good sample.
"""
import datetime
import socket
import sys
import time

sys.path.insert(0, "tools/balatro")
import rpc  # noqa: E402


def sample(host: str, port: int, timeout: float) -> str:
    return rpc.send(host, port, "return __LAUNCHER_STATS()", timeout)


def main() -> int:
    host = sys.argv[1] if len(sys.argv) > 1 else "192.168.131.151"
    out = sys.argv[2]
    interval = float(sys.argv[3]) if len(sys.argv) > 3 else 2.0
    n = 0
    with open(out, "a", buffering=1) as fh:
        while True:
            stamp = datetime.datetime.now(datetime.timezone.utc).isoformat()
            try:
                reply = sample(host, 9026, 10.0)
                n += 1
                fh.write(f"{stamp} alive {reply.strip()}\n")
            except (OSError, ConnectionError, socket.timeout) as exc:
                fh.write(f"{stamp} DEAD after {n} samples: "
                         f"{type(exc).__name__}: {exc}\n")
                return 0
            time.sleep(interval)


if __name__ == "__main__":
    raise SystemExit(main())
