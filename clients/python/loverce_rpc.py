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
import threading
import time
from dataclasses import dataclass, field
from typing import Any

DEFAULT_PORT = 9026
OPENER = b"JSONRPC/1\n"
# An empty frame: a length with nothing after it. Not a request, never
# answered; it says the sender is still there. A follower answers every
# `log` frame with one, which is how the launcher tells a follower that is
# quiet from one that is gone.
HEARTBEAT = b"\x00\x00\x00\x00"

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
        # Frames the launcher sent of its own accord - log lines - that
        # arrived while a reply was being waited for. A subscribed
        # connection carries both, so a call puts these aside instead of
        # mistaking one for its answer.
        self._notices: list[dict] = []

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
        self._notices.clear()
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
            except (TimeoutError, socket.timeout) as e:
                # A read that ran out of time having taken nothing is the
                # caller's to decide about: following a quiet log does that
                # on purpose. One that already has bytes is a frame cut in
                # half, which no caller can do anything with.
                if not parts:
                    raise
                raise RpcTransportError("timed out in the middle of a frame") from e
            except OSError as e:
                raise RpcTransportError(f"recv: {e}") from e
            if not b:
                raise RpcTransportError("connection closed by peer")
            parts.append(b)
            n -= len(b)
        return b"".join(parts)

    def _read_frame(self) -> dict:
        length = int.from_bytes(self._recv_exact(4), "little")
        if length > 8 * 1024 * 1024:
            raise RpcTransportError(f"implausible reply length {length}")
        try:
            body = self._recv_exact(length)
        except (TimeoutError, socket.timeout) as e:
            raise RpcTransportError("timed out in the middle of a frame") from e
        return _json.loads(body.decode("utf-8", "replace"))

    @staticmethod
    def _is_notice(frame_: dict) -> bool:
        """A frame the launcher sent by itself: a method and no id."""
        return "method" in frame_ and frame_.get("id") is None

    def _beat(self) -> None:
        """Answer a frame the launcher sent by itself: this end still reads.

        One that cannot be written is not an error of its own: the
        connection is broken, and the next read says so.
        """
        try:
            if self._sock is not None:
                self._sock.sendall(HEARTBEAT)
        except OSError:
            pass

    def _read_reply(self) -> dict:
        while True:
            frame_ = self._read_frame()
            if self._is_notice(frame_):
                self._beat()
                self._notices.append(frame_)
                continue
            return frame_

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

    # ------------------------------------------------------------- the log
    #
    # The launcher's log, pushed rather than polled. The state that writes a
    # line hands it to the state that serves RPC, which writes it to every
    # connection that subscribed. Nothing here asks whether there is
    # something new; it reads.
    #
    # Every batch carries the numbers of its lines, so "nothing new" and "I
    # missed some" never look alike: compare `first` with the `last` already
    # held.

    def tail_logs(self, from_: int | None = None) -> dict:
        """The end of the log, once. Subscribes to nothing.

        Returns {"first", "last", "held", "lines"}.
        """
        return self.call("log.tail", {"from": from_})

    def subscribe_logs(self, from_: int | None = None,
                       keepalive: float | None = None) -> dict:
        """Follow the log on this connection.

        What the launcher holds comes back at once; every line after it
        arrives by itself, read with next_log() or follow_logs(). The
        connection stays usable for ordinary calls.

        IT HAS TO BE READ. Every batch is answered with a heartbeat as it
        is read, and a follower the launcher hears nothing from for about
        twice its keepalive is told so and closed: that is how a client
        that vanished is found. `keepalive` asks for a shorter one than the
        default 25 s (1 to 60); the reply's "keepalive" says which applies.
        Code that looks at the log only now and then wants LogFollower,
        which reads in the background, or tail_logs().
        """
        params: dict = {"from": from_}
        if keepalive is not None:
            params["keepalive"] = keepalive
        return self.call("log.subscribe", params)

    def unsubscribe_logs(self) -> dict:
        """Stop following. The reply says where the subscription stood."""
        return self.call("log.unsubscribe")

    def next_log(self, wait: float = 70.0) -> dict | None:
        """The next batch of log lines, waiting at most `wait` seconds.

        None means the launcher said nothing in that time. That is not an
        error and not proof it is gone: the server writes an empty batch
        every keepalive, so silence past about twice that is the connection
        rather than the log. A batch with an "end" key is the last one: the
        launcher ended the subscription and says why.
        """
        if self._notices:
            return self._notices.pop(0).get("params") or {}
        self.connect()
        assert self._sock is not None
        previous = self._sock.gettimeout()
        self._sock.settimeout(wait)
        try:
            frame_ = self._read_frame()
        except (TimeoutError, socket.timeout):
            return None
        except RpcTransportError:
            self.close()
            raise
        finally:
            if self._sock is not None:
                self._sock.settimeout(previous)
        if not self._is_notice(frame_):
            # A reply with nobody waiting for it: this connection's framing
            # is no longer understood, so it is not reused.
            self.close()
            raise RpcTransportError(f"unexpected reply while following: {frame_}")
        self._beat()
        return frame_.get("params") or {}

    def follow_logs(self, from_: int | None = None, wait: float | None = None,
                    keepalive: float | None = None):
        """Yield log lines as the launcher writes them, forever.

        Each item is (number, text). A gap - lines written while this was
        not reading, and already dropped by the launcher - is yielded as
        (number, None) before the first line after it, so a caller never
        silently stitches two pieces of a log together.

        The loop that consumes this has to keep consuming: the launcher is
        only answered when a batch is read (see subscribe_logs). Use
        LogFollower when the consumer may be busy elsewhere.

        Raises RpcTransportError when the launcher stops sending even its
        keepalive, which is what a closed title or a lost network looks
        like, and when the launcher ends the subscription itself: it heard
        nothing from this follower, or a newer follower took its place (at
        most two connections follow at once).
        """
        batch = self.subscribe_logs(from_, keepalive)
        yield from self._follow(batch, 0 if from_ is None else from_, wait)

    def _follow(self, batch: dict, after: int, wait: float | None):
        """follow_logs from a subscription that has already been answered."""
        if wait is None:
            wait = 2 * float(batch.get("keepalive") or 25.0) + 20
        while True:
            first = int(batch.get("first", after + 1))
            if after and first > after + 1:
                yield (first, None)
            for index, line in enumerate(batch.get("lines") or []):
                yield (first + index, line)
            after = max(after, int(batch.get("last", after)))
            if batch.get("end"):
                raise RpcTransportError(
                    f"the launcher stopped sending the log: {batch['end']}")
            batch = self.next_log(wait)
            if batch is None:
                raise RpcTransportError(
                    f"the launcher sent nothing for {wait:g} s, not even its "
                    "keepalive: the title was closed, the console slept, or "
                    "the network went")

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


class LogFollower:
    """The launcher's log, collected in the background.

    For code that looks at the log now and then - a test harness between
    steps, a tool an LLM calls - rather than sitting in a loop reading it.
    A thread with a connection of its own reads every line as the launcher
    pushes it and answers the launcher's keepalives, so the subscription
    stays alive however long the caller is busy; the lines wait here.

        with LogFollower("192.168.1.20") as log:
            client.run_payload("payloads/survey")
            for number, line in log.lines(after=seen):
                ...
            hit = log.wait_for("campaign finished", timeout=600)

    Lines are (number, text), numbered as the launcher numbers them. Where
    lines were lost - dropped by the launcher before they could be sent, or
    here because more than `keep` were waiting - there is a (number, None)
    entry before the first line after the gap.

    It does not reconnect. When the connection ends, `error` says why and
    `alive` is false; what was collected stays readable.
    """

    def __init__(self, host: str, port: int = DEFAULT_PORT, keep: int = 5000,
                 keepalive: float | None = None, timeout: float = 15.0):
        self._client = LauncherClient(host, port, timeout)
        self._keepalive = keepalive
        self._keep = max(2, keep)
        self._held: list[tuple[int, str | None]] = []
        self._changed = threading.Condition()
        self._thread: threading.Thread | None = None
        self._stopping = False
        #: Why following stopped, once it has; None while it is going.
        self.error: Exception | None = None

    @property
    def alive(self) -> bool:
        return self._thread is not None and self._thread.is_alive()

    def start(self) -> "LogFollower":
        """Subscribe and start collecting. Raises if the launcher refuses."""
        if self._thread is not None:
            return self
        # Subscribing here, not in the thread, so that a launcher that
        # cannot be reached is an exception where the caller can see it.
        opening = self._client.subscribe_logs(keepalive=self._keepalive)
        lines = self._client._follow(opening, 0, None)
        self._thread = threading.Thread(target=self._collect, args=(lines,),
                                        name="loverce-log-follower", daemon=True)
        self._thread.start()
        return self

    def stop(self) -> None:
        """Stop collecting and close the connection."""
        self._stopping = True
        sock = self._client._sock
        if sock is not None:
            # Closing a socket does not wake a thread blocked reading it;
            # shutting it down does.
            try:
                sock.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
        if self._thread is not None:
            self._thread.join(timeout=5)
        self._client.close()

    def __enter__(self) -> "LogFollower":
        return self.start()

    def __exit__(self, *exc) -> None:
        self.stop()

    def _take(self, item: tuple[int, str | None]) -> None:
        with self._changed:
            self._held.append(item)
            excess = len(self._held) - self._keep
            if excess > 0:
                # Drop the oldest, and one more to make room for a mark that
                # says lines are missing before what is left.
                del self._held[:excess + 1]
                if self._held[0][1] is not None:
                    self._held.insert(0, (self._held[0][0], None))
            self._changed.notify_all()

    def _collect(self, lines) -> None:
        try:
            for item in lines:
                self._take(item)
        except (RpcError, RpcTransportError, OSError) as exc:
            if not self._stopping:
                self.error = exc
        finally:
            with self._changed:
                self._changed.notify_all()

    def lines(self, after: int = 0) -> list[tuple[int, str | None]]:
        """Everything collected with a number above `after`, oldest first."""
        with self._changed:
            return [item for item in self._held if item[0] > after]

    def last(self) -> int:
        """The number of the newest line collected; 0 when there is none."""
        with self._changed:
            return self._held[-1][0] if self._held else 0

    def wait_for(self, text: str, timeout: float, after: int = 0) -> tuple[int, str] | None:
        """Wait until a line containing `text` has been collected.

        Looks at lines numbered above `after`, including ones already here.
        Returns the first such (number, line), or None when the timeout runs
        out or following stops first.
        """
        deadline = time.monotonic() + timeout
        with self._changed:
            while True:
                for number, line in self._held:
                    if number > after and line is not None and text in line:
                        return (number, line)
                # What has been looked at is not looked at again.
                if self._held:
                    after = max(after, self._held[-1][0])
                remaining = deadline - time.monotonic()
                if remaining <= 0 or not self.alive:
                    return None
                self._changed.wait(min(remaining, 1.0))
