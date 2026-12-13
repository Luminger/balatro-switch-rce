"""JSON-RPC 2.0 client for the launcher's RPC server.

Wire: the connection opens with "JSONRPC/1\n", then 4-byte LE length
+ one JSON-RPC 2.0 message per frame, persistent connection.

Library:
    from loverce_rpc import LauncherClient, RpcError, RpcTransportError
    with LauncherClient("192.168.131.152") as c:
        print(c.eval("return 41+1"))          # -> 42
        c.load("fs.svc", open("svc.lua").read())

The client owns the marshalling (params in, typed results out) and the
error taxonomy (spec codes -32700..-32603 plus app codes 100..104). It
NEVER retransmits: a call that loses its transport raises RpcTransportError
carrying the unresolved request; settle() resolves its outcome afterwards
through the server journal, by request digest.

This is the scripting client: it has no command line. People use the
`loverce` binary; tools and language models import this.
"""
from __future__ import annotations

import json as _json
import socket
from dataclasses import dataclass, field
from typing import Any

DEFAULT_PORT = 9026
OPENER = b"JSONRPC/1\n"

APP_ERROR_NAMES = {
    100: "compile error",
    101: "runtime error",
    102: "eval quota exceeded",
    103: "request too large",
    104: "unserializable result",
}


def fnv32a(data: bytes) -> str:
    """FNV-1a over the first 4096 bytes, low byte xor only.

    Byte-for-byte parity with the server's journal digest. Two Lua-isms
    are replicated exactly: only the hash's LOW byte is xored with each
    input byte (Lua 5.1 has no bitops), and the FNV multiply is done in
    DOUBLE arithmetic - Lua numbers are doubles, and h*16777619 exceeds
    2^53, so exact integer math would diverge from the server.
    """
    h = 2166136261
    for b in data[:4096]:
        low = h & 0xFF
        x = low ^ b                     # single-byte xor == the Lua xor8
        h = (x | (h & 0xFFFFFF00))
        h = int(float(h) * 16777619.0 % 4294967296.0)
    return f"{h >> 16:04x}{h & 0xFFFF:04x}"


def frame(payload: bytes) -> bytes:
    return len(payload).to_bytes(4, "little") + payload


@dataclass
class PendingRequest:
    """An unresolved call: the transport died before the reply arrived."""
    id: int
    method: str
    params: dict | None
    digest: str


class RpcError(Exception):
    """A JSON-RPC error response. code/message/data per the spec."""

    def __init__(self, code: int, message: str, data: Any = None):
        self.code = code
        self.message = message
        self.data = data
        name = APP_ERROR_NAMES.get(code)
        label = f"rpc error {code}" + (f" ({name})" if name else "")
        super().__init__(f"{label}: {message}"
                         + (f" :: {data!r}" if data is not None else ""))


class RpcTransportError(Exception):
    """Connection-level failure. The request was NOT confirmed delivered.

    Never re-send: use settle() to learn the outcome of .request through
    the server journal instead.
    """

    def __init__(self, message: str, request: PendingRequest | None = None):
        self.request = request
        super().__init__(message)


@dataclass
class JournalOutcome:
    entry: dict
    resolved: bool = False      # a complete reply is available in .result

    @property
    def state(self) -> str:
        return self.entry.get("state", "?")

    @property
    def result(self) -> Any:
        """The parsed reply if the journal head captured it whole."""
        if not self.resolved:
            return None
        return self.entry.get("_parsed")

    @property
    def code(self) -> int:
        return int(self.entry.get("code", -1))


# --------------------------------------------------------------- payloads
# A bundled payload is a self-contained Lua file that returns a spec table;
# see payloads/README.md and src/lua/launcher/payload.lua.
#
# The file is wrapped in a function rather than quoted into a string, so
# nothing has to be escaped and a syntax error inside a payload is reported
# against the payload's own lines.
#
# Payloads run on the MAIN thread. The worker that normally serves RPC has
# no-op log and fingerprint stubs and a shim love, so a payload evaluated
# there would answer from a state that merely looks like the launcher.
PAYLOAD_TARGET = "main"


def lua_args(args: list[str]) -> str:
    """Render CLI arguments as a Lua table literal of strings."""
    rendered = []
    for a in args:
        body = a.replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n")
        rendered.append('"' + body + '"')
    return "{" + ", ".join(rendered) + "}"


def payload_chunk(source: str, args: list[str] | None = None) -> str:
    """Wrap a payload file into a chunk the launcher can evaluate."""
    return ("local spec = (function()\n"
            + source
            + "\nend)()\n"
            + "return require('launcher.payload').invoke(spec, "
            + lua_args(args or []) + ")\n")


def is_module_name(name: str) -> bool:
    """Whether `name` can be staged: dot-separated parts of letters, digits,
    `_` and `-`. The name is written into a Lua string literal, so anything
    else is refused rather than escaped."""
    return bool(name) and all(
        part and all(c.isascii() and (c.isalnum() or c in "_-") for c in part)
        for part in name.split("."))


def module_names(root: str, files: list[str], prefix: str = "") -> list[tuple[str, str]]:
    """The modules a directory of Lua files provides, in staging order.

    `root` is the directory's own name and `files` are paths inside it, with
    `/` between parts. A file is required by its path with dots for slashes,
    under the directory's name, without `.lua` and without a trailing
    `init`. Files that are not Lua are not modules. Shallower paths come
    first, so a package's own modules exist before anything deeper that
    requires them while loading. Returns (module name, path) pairs.
    """
    out = []
    for path in sorted((f for f in files if f.endswith(".lua")),
                       key=lambda f: (f.count("/") + 1, f)):
        parts = [root] + path[:-4].split("/")
        if parts[-1] == "init":
            parts.pop()
        name = ".".join(parts)
        out.append((f"{prefix}.{name}" if prefix else name, path))
    return out


class LauncherClient:
    def __init__(self, host: str, port: int = DEFAULT_PORT, timeout: float = 15.0):
        self.host = host
        self.port = port
        self.timeout = timeout
        self._sock: socket.socket | None = None
        self._next_id = 1

    # ------------------------------------------------------------ transport
    def connect(self) -> None:
        if self._sock is not None:
            return
        try:
            self._sock = socket.create_connection((self.host, self.port),
                                                   timeout=self.timeout)
            self._sock.sendall(OPENER)
        except OSError as e:
            self._sock = None
            raise RpcTransportError(f"connect {self.host}:{self.port}: {e}") from e

    def close(self) -> None:
        if self._sock is not None:
            try:
                self._sock.close()
            finally:
                self._sock = None

    def __enter__(self) -> "LauncherClient":
        self.connect()
        return self

    def __exit__(self, *exc) -> None:
        self.close()

    def _recv_exact(self, n: int) -> bytes:
        assert self._sock is not None
        parts = []
        while n > 0:
            try:
                b = self._sock.recv(min(n, 65536))
            except OSError as e:
                raise RpcTransportError(f"recv: {e}") from e
            if not b:
                raise RpcTransportError("connection closed by peer")
            parts.append(b)
            n -= len(b)
        return b"".join(parts)

    def _read_reply(self) -> dict:
        length = int.from_bytes(self._recv_exact(4), "little")
        if length > 8 * 1024 * 1024:
            raise RpcTransportError(f"implausible reply length {length}")
        return _json.loads(self._recv_exact(length).decode("utf-8", "replace"))

    # ---------------------------------------------------------------- calls
    def call(self, method: str, params: dict | None = None,
             id: int | None = None) -> Any:
        """One request -> one result. Raises RpcError / RpcTransportError."""
        self.connect()
        if id is None:
            id = self._next_id
            self._next_id += 1
        request = {"jsonrpc": "2.0", "id": id, "method": method}
        if params is not None:
            request["params"] = params
        payload = _json.dumps(request, ensure_ascii=False,
                              separators=(",", ":")).encode()
        pending = PendingRequest(id=id, method=method, params=params,
                                 digest=fnv32a(payload))
        try:
            self._sock.sendall(frame(payload))
            reply = self._read_reply()
        except (RpcTransportError, OSError) as e:
            self.close()
            raise RpcTransportError(str(e), pending) from e
        if reply.get("id") != id:
            self.close()
            raise RpcTransportError(
                f"reply id {reply.get('id')!r} does not match request {id}",
                pending)
        if "error" in reply and reply["error"] is not None:
            err = reply["error"]
            raise RpcError(err.get("code", -32603),
                           err.get("message", "unknown error"),
                           err.get("data"))
        return reply.get("result")

    def notify(self, method: str, params: dict | None = None) -> None:
        """A notification: executed server-side, never answered."""
        self.connect()
        request = {"jsonrpc": "2.0", "method": method}
        if params is not None:
            request["params"] = params
        payload = _json.dumps(request, ensure_ascii=False,
                              separators=(",", ":")).encode()
        try:
            self._sock.sendall(frame(payload))
        except OSError as e:
            self.close()
            raise RpcTransportError(str(e)) from e

    # ------------------------------------------------------------- methods
    def ping(self) -> dict:
        return self.call("ping")

    def eval(self, chunk: str, quota: int | None = None,
             target: str | None = None, timeout: float | None = None) -> Any:
        """Evaluate a chunk on the console.

        target selects WHICH Lua state runs it. The default is the state
        serving the connection, which for a worker-hosted server is the
        worker's own VM. Pass "main" to inspect the launcher's state - the
        launcher table and the console - at the cost of waiting for a
        thread that may be painting a frame, blocked in a native call, or
        wedged entirely.
        """
        params: dict[str, Any] = {"chunk": chunk}
        if quota is not None:
            params["quota"] = quota
        if target is not None:
            params["target"] = target
        if timeout is not None:
            params["timeout"] = timeout
        return self.call("eval", params)

    def payload(self, source: str, args: list[str] | None = None,
                timeout: float | None = None) -> Any:
        """Push and run a bundled payload. Always on the main thread."""
        return self.eval(payload_chunk(source, args), target=PAYLOAD_TARGET,
                         timeout=timeout)

    def run_payload(self, path, args: list[str] | None = None,
                    timeout: float | None = None) -> Any:
        """Run a payload from disk: one Lua file, or a directory.

        A directory is a payload when it has a `main.lua`, which is what
        runs. Every other Lua file in it is staged into the main state
        first, as a module under the directory's name, so `main.lua` can
        require them: `lib/util.lua` in `survey/` is `survey.lib.util`.
        """
        import pathlib
        path = pathlib.Path(path).resolve()
        if not path.is_dir():
            return self.payload(path.read_text(), args, timeout)
        main = path / "main.lua"
        if not main.is_file():
            raise ValueError(f"{path}: not a payload: a payload directory has a main.lua")
        files = [p.relative_to(path).as_posix() for p in path.rglob("*.lua") if p != main]
        for name, relative in module_names(path.name, files):
            self.stage_module(name, (path / relative).read_text(), target=PAYLOAD_TARGET)
        return self.payload(main.read_text(), args, timeout)

    def load(self, name: str, source: str) -> dict:
        return self.call("load", {"name": name, "source": source})

    def stage_module(self, name: str, source: str, target: str = "main",
                     timeout: int = 60) -> str:
        """Install a module into one of the launcher's Lua states.

        Either VM can run SDK code: a worker's socket I/O is native calls,
        and a service session works from a worker thread. `load` stages into
        the worker but leaves package.loaded alone, so it quietly does
        nothing for a module already required; this replaces both tables.
        They are real globals, so an eval chunk can write into them even
        though it cannot create a global of its own.

        package.loaded is cleared first: require() answers from it, so
        staging over an already-required module would otherwise do nothing
        and the console would keep running the version it first loaded.
        """
        if not is_module_name(name):
            raise ValueError(f"{name!r} cannot be a module name")
        chunk = (f'package.loaded["{name}"] = nil\n'
                 f'package.preload["{name}"] = function(...)\n'
                 f'{source}\nend\n'
                 f'return "{name}"')
        return self.eval(chunk, target=target, timeout=timeout)

    def journal(self, after_seq: int = 0) -> list[dict]:
        return self.call("journal", {"after_seq": after_seq})

    def timings(self, after_seq: int = 0) -> list[dict]:
        """Console-side durations for recent requests.

        A round trip measured here includes the network, this client, and
        whatever the console's scheduler was doing - on a handheld over
        Wi-Fi that is most of it. The server stamps t0 when it starts a
        request and t1 when the reply is framed, both from the console's
        own clock, so the difference is what the work actually cost.

        That distinction matters for anything timing-sensitive: a
        measurement taken from this side cannot tell a slow operation
        from a slow network, and calibrating against the wrong one tunes
        for the wrong thing.

        Returns [{seq, method, duration, state, code}] oldest first, for
        entries that have completed.
        """
        out = []
        for entry in self.journal(after_seq):
            t0, t1 = entry.get("t0"), entry.get("t1")
            if t0 is None or t1 is None:
                continue
            out.append({"seq": entry.get("seq"),
                        "method": entry.get("method"),
                        "duration": t1 - t0,
                        "state": entry.get("state"),
                        "code": entry.get("code")})
        return out

    def timed(self, method: str, params: dict | None = None):
        """Call, then report what it cost on the console.

        Returns (result, duration_seconds). The duration is the server's
        own t1 - t0 for this exact request, matched by sequence number -
        not a round trip, and not another request that happened to follow.
        duration is None when the journal no longer holds the entry (it is
        a 64-deep ring, so a busy server can age one out).
        """
        before = self.call("ping")["seq"]
        result = self.call(method, params)
        duration = None
        for entry in self.timings(before):
            if entry["method"] == method and entry["seq"] > before:
                duration = entry["duration"]
                break
        return result, duration

    def attest(self) -> dict:
        return self.call("attest")

    # ------------------------------------------------- outcome settlement
    def settle(self, pending: PendingRequest) -> JournalOutcome:
        """Resolve a lost request through the journal. Never resends.

        Returns the journal entry for the request's digest: state "done"
        with a parseable head means the outcome is known (and, if the
        reply was short enough to fit in the head, fully decoded);
        "running" means the server is still executing it; an absent
        entry means it never arrived.
        """
        entries = self.journal(0)
        for entry in entries:
            if entry.get("digest") == pending.digest:
                outcome = JournalOutcome(entry)
                head = entry.get("head")
                if isinstance(head, str) and head.startswith("{"):
                    try:
                        outcome.resolved = True
                        entry["_parsed"] = _json.loads(head)
                    except ValueError:
                        outcome.resolved = False
                return outcome
        return JournalOutcome({"state": "absent"})
