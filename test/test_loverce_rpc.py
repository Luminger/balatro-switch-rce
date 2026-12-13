"""Offline JSON-RPC client tests; no network, plus Lua codec interop."""
import json
import pathlib
import subprocess
import sys
import unittest
from unittest import mock

_ROOT = __import__("pathlib").Path(__file__).resolve().parents[1]
for _dir in (_ROOT, _ROOT / "build", _ROOT / "clients" / "python"):
    if str(_dir) not in __import__("sys").path:
        __import__("sys").path.insert(0, str(_dir))
import loverce_rpc

ROOT = pathlib.Path(__file__).resolve().parents[1]


class SharedVectorTests(unittest.TestCase):
    """The vectors src/rust/loverce-proto is held to as well.

    Two clients implement one protocol. Each is checked against this file,
    so neither can drift from the other without a test failing.
    """

    @classmethod
    def setUpClass(cls):
        cls.vectors = json.loads((ROOT / "test" / "protocol_vectors.json").read_text())

    def test_constants(self):
        v = self.vectors
        self.assertEqual(bytes.fromhex(v["opener_hex"]), loverce_rpc.OPENER)
        self.assertEqual(v["default_port"], loverce_rpc.DEFAULT_PORT)
        self.assertEqual(v["payload_target"], loverce_rpc.PAYLOAD_TARGET)
        self.assertEqual({int(code): name for code, name in v["app_error_names"].items()},
                         loverce_rpc.APP_ERROR_NAMES)

    def test_digest_frame_and_lua_rendering(self):
        v = self.vectors
        for case in v["fnv32a"]:
            data = b"".join(bytes.fromhex(part["hex"]) * part["times"] for part in case["parts"])
            self.assertEqual(loverce_rpc.fnv32a(data), case["digest"])
        for case in v["frame"]:
            self.assertEqual(loverce_rpc.frame(bytes.fromhex(case["payload_hex"])).hex(),
                             case["frame_hex"])
        for case in v["lua_args"]:
            self.assertEqual(loverce_rpc.lua_args(case["args"]), case["lua"])
        for case in v["payload_chunk"]:
            self.assertEqual(loverce_rpc.payload_chunk(case["source"], case["args"]),
                             case["chunk"])

    def test_module_naming(self):
        for case in self.vectors["module_names"]:
            self.assertEqual(
                [list(pair) for pair in
                 loverce_rpc.module_names(case["root"], case["files"], case["prefix"])],
                case["modules"])
        for name, valid in self.vectors["is_module_name"].items():
            self.assertEqual(loverce_rpc.is_module_name(name), valid, name)
        with self.assertRaises(ValueError):
            loverce_rpc.LauncherClient("unused").stage_module('quo"te', "return 1")

    def test_a_payload_directory_stages_its_modules_then_runs_main(self):
        import tempfile
        client = loverce_rpc.LauncherClient("unused")
        with tempfile.TemporaryDirectory() as temp:
            payload = pathlib.Path(temp) / "survey"
            (payload / "lib").mkdir(parents=True)
            (payload / "main.lua").write_text("return {payload='survey'}")
            (payload / "lib" / "util.lua").write_text("return {}")
            (payload / "notes.txt").write_text("not a module")
            with mock.patch.object(client, "eval", return_value="ran") as sent:
                self.assertEqual(client.run_payload(payload, ["a"]), "ran")
            chunks = [call.args[0] for call in sent.call_args_list]
            self.assertEqual(len(chunks), 2)
            self.assertIn('package.preload["survey.lib.util"]', chunks[0])
            self.assertEqual(chunks[1], loverce_rpc.payload_chunk("return {payload='survey'}", ["a"]))
            self.assertTrue(all(call.kwargs["target"] == "main" for call in sent.call_args_list))
            # A directory without a main.lua is a module tree, not a payload.
            (payload / "main.lua").unlink()
            with self.assertRaisesRegex(ValueError, "not a payload"):
                client.run_payload(payload)

    def test_staging_chunk(self):
        client = loverce_rpc.LauncherClient("unused")
        for case in self.vectors["stage_chunk"]:
            with mock.patch.object(client, "eval", return_value=case["name"]) as sent:
                client.stage_module(case["name"], case["source"])
            self.assertEqual(sent.call_args.args[0], case["chunk"])


class CodecTests(unittest.TestCase):
    def test_fnv32a_matches_lua(self):
        # parity with the server-side journal digest, computed by running
        # the actual Lua implementation
        vectors = ["", "a", "hello world", "x" * 5000,
                   json.dumps({"jsonrpc": "2.0", "id": 1, "method": "eval",
                               "params": {"chunk": "return 41+1"}})]
        lua_script = (
            'package.path="src/lua/?.lua;"..package.path\n'
            'local function dig(s)\n'
            '  local h=2166136261\n'
            '  local xor8=function(a,b)\n'
            '    local r,p=0,1\n'
            '    for _=1,8 do\n'
            '      if a%2~=b%2 then r=r+p end\n'
            '      a,b=math.floor(a/2),math.floor(b/2) p=p*2\n'
            '    end\n'
            '    return r\n'
            '  end\n'
            '  local n=math.min(#s,4096)\n'
            '  for i=1,n do\n'
            '    h=xor8(h%256,s:byte(i))+math.floor(h/256)*256\n'
            '    h=(h*16777619)%4294967296\n'
            '  end\n'
            '  return ("%04x%04x"):format(math.floor(h/65536),h%65536)\n'
            'end\n'
            'local vs={' + ",".join(json.dumps(v) for v in vectors) + '}\n'
            'for _,v in ipairs(vs) do print(dig(v)) end\n'
        )
        lua = subprocess.run(
            ["luajit", "-e", lua_script],
            cwd=ROOT, capture_output=True, text=True, timeout=30)
        self.assertEqual(lua.returncode, 0, lua.stderr)
        expected = lua.stdout.split()
        for src, want in zip(vectors, expected):
            self.assertEqual(loverce_rpc.fnv32a(src.encode()), want,
                             f"digest mismatch for {src[:30]!r}")

    def test_frame_round_trip(self):
        self.assertEqual(loverce_rpc.frame(b""), b"\x00\x00\x00\x00")
        self.assertEqual(loverce_rpc.frame(b"abc"), b"\x03\x00\x00\x00abc")


class CallTests(unittest.TestCase):
    def _client_with_replies(self, replies):
        client = loverce_rpc.LauncherClient("127.0.0.1")
        sock = mock.MagicMock()
        sent = []

        def sendall(data):
            sent.append(data)

        sock.sendall.side_effect = sendall
        reads = [loverce_rpc.frame(r.encode()) for r in replies]
        flat = b"".join(reads)
        pos = [0]

        def recv(n):
            chunk = flat[pos[0]:pos[0] + n]
            pos[0] += len(chunk)
            if not chunk:
                raise ConnectionResetError()
            return chunk

        sock.recv.side_effect = recv
        with mock.patch.object(loverce_rpc.socket, "create_connection",
                              return_value=sock):
            client.connect()
        return client, sock, sent

    def test_eval_result_and_wire_format(self):
        reply = {"jsonrpc": "2.0", "id": 1, "result": 42}
        client, sock, sent = self._client_with_replies([json.dumps(reply)])
        self.assertEqual(client.eval("return 41+1"), 42)
        # wire: magic once, then one frame with the exact request json
        self.assertEqual(sent[0], loverce_rpc.OPENER)
        request = json.loads(sent[1][4:].decode())
        self.assertEqual(request["method"], "eval")
        self.assertEqual(request["params"]["chunk"], "return 41+1")
        self.assertNotIn("quota", request["params"])
        pending_digest = loverce_rpc.fnv32a(sent[1][4:])
        self.assertEqual(len(pending_digest), 8)

    def test_error_taxonomy(self):
        reply = {"jsonrpc": "2.0", "id": 1, "error": {
            "code": 101, "message": "boom",
            "data": {"traceback": "...", "output": None}}}
        client, _, _ = self._client_with_replies([json.dumps(reply)])
        with self.assertRaises(loverce_rpc.RpcError) as ctx:
            client.eval("error('boom')")
        self.assertEqual(ctx.exception.code, 101)
        self.assertEqual(ctx.exception.data["traceback"], "...")
        self.assertIn("runtime error", str(ctx.exception))

    def test_transport_loss_carries_unresolved_request(self):
        client, sock, sent = self._client_with_replies([])
        # no reply ever arrives: recv raises ConnectionResetError inside
        with mock.patch.object(client, "_read_reply",
                               side_effect=loverce_rpc.RpcTransportError("recv: reset")):
            with self.assertRaises(loverce_rpc.RpcTransportError) as ctx:
                client.eval("return 1")
        pending = ctx.exception.request
        self.assertIsNotNone(pending)
        self.assertEqual(pending.method, "eval")
        self.assertEqual(pending.digest,
                         loverce_rpc.fnv32a(sent[1][4:]))

    def test_settle_resolves_from_journal_head(self):
        request = {"jsonrpc": "2.0", "id": 1, "method": "ping"}
        payload = json.dumps(request).encode()
        head = json.dumps({"jsonrpc": "2.0", "id": 1, "result": {"seq": 7}})
        entries = [{"seq": 1, "digest": loverce_rpc.fnv32a(payload),
                    "state": "done", "code": 0, "head": head}]
        reply = {"jsonrpc": "2.0", "id": 1, "result": entries}
        client, _, _ = self._client_with_replies([json.dumps(reply)])
        pending = loverce_rpc.PendingRequest(id=1, method="ping", params=None,
                                        digest=loverce_rpc.fnv32a(payload))
        outcome = client.settle(pending)
        self.assertTrue(outcome.resolved)
        self.assertEqual(outcome.result["result"]["seq"], 7)
        self.assertEqual(outcome.state, "done")

    def test_settle_reports_absent_and_running(self):
        entries = [{"seq": 1, "digest": "deadbeefdeadbeef", "state": "running"}]
        reply = {"jsonrpc": "2.0", "id": 1, "result": entries}
        client, _, _ = self._client_with_replies([json.dumps(reply)])
        pending = loverce_rpc.PendingRequest(id=1, method="eval", params=None,
                                        digest="0000000000000000")
        outcome = client.settle(pending)
        self.assertEqual(outcome.state, "absent")
        self.assertFalse(outcome.resolved)


class PayloadTests(unittest.TestCase):
    """The wrapper must not alter a payload's source or its line numbers."""

    SOURCE = 'return {\n    payload = "x",\n    run = function() return "]]" end,\n}'

    def test_source_is_embedded_verbatim(self):
        chunk = loverce_rpc.payload_chunk(self.SOURCE)
        # Wrapped as a function body, never quoted: a payload containing
        # Lua's own string delimiters cannot break out of the chunk.
        self.assertIn(self.SOURCE, chunk)
        self.assertTrue(chunk.startswith("local spec = (function()\n"))
        self.assertIn("require('launcher.payload').invoke(spec, {})", chunk)

    def test_payload_keeps_its_own_line_numbers(self):
        # One wrapper line before the source, so a reported line number is
        # the payload's line plus one and stays trivially correctable.
        chunk = loverce_rpc.payload_chunk(self.SOURCE)
        self.assertEqual(chunk.splitlines().index(self.SOURCE.splitlines()[0]), 1)

    def test_arguments_render_as_lua_strings(self):
        self.assertEqual(loverce_rpc.lua_args([]), "{}")
        self.assertEqual(loverce_rpc.lua_args(["lines"]), '{"lines"}')
        self.assertEqual(loverce_rpc.lua_args(["a", "b"]), '{"a", "b"}')
        # Quotes, backslashes and newlines are escaped, so an argument
        # cannot terminate the literal and inject Lua.
        self.assertEqual(loverce_rpc.lua_args(['he said "hi"']),
                         '{"he said \\"hi\\""}')
        self.assertEqual(loverce_rpc.lua_args(["back\\slash"]),
                         '{"back\\\\slash"}')
        self.assertEqual(loverce_rpc.lua_args(["two\nlines"]), '{"two\\nlines"}')

    def test_bundled_payloads_are_wrappable(self):
        root = pathlib.Path(__file__).resolve().parents[1]
        found = sorted((root / "payloads").glob("*.lua"))
        self.assertTrue(found, "no bundled payloads found")
        for path in found:
            with self.subTest(payload=path.name):
                chunk = loverce_rpc.payload_chunk(path.read_text(), ["arg"])
                self.assertIn("invoke(spec, {\"arg\"})", chunk)

    def test_payloads_run_on_the_main_thread(self):
        # A worker's log and fingerprint modules are stubs, so a payload
        # evaluated there would report from the wrong state.
        self.assertEqual(loverce_rpc.PAYLOAD_TARGET, "main")
        sent = {}

        class Client(loverce_rpc.LauncherClient):
            def __init__(self):
                pass

            def eval(self, chunk, quota=None, target=None, timeout=None):
                sent.update(chunk=chunk, target=target)
                return "ok"

        self.assertEqual(Client().payload(self.SOURCE, ["lines"]), "ok")
        self.assertEqual(sent["target"], "main")
        self.assertIn('{"lines"}', sent["chunk"])


if __name__ == "__main__":
    unittest.main()


class TimingTests(unittest.TestCase):
    """Console-side durations.

    A round trip measured by the client includes the network and the
    console's scheduler; over Wi-Fi to a handheld that is most of it. The
    server stamps t0 and t1 from its own clock, so the difference is what
    the work cost. Calibrating against the wrong one tunes for the wrong
    thing, which is the whole reason these exist.
    """

    class FakeClient(loverce_rpc.LauncherClient):
        def __init__(self, entries, seq=10):
            self._entries = entries
            self._seq = seq
            self.calls = []

        def call(self, method, params=None):
            self.calls.append((method, params))
            if method == "ping":
                return {"seq": self._seq}
            if method == "journal":
                after = (params or {}).get("after_seq", 0)
                return [e for e in self._entries if e["seq"] > after]
            return "result-of-" + method

    def test_timings_reports_server_side_duration(self):
        c = self.FakeClient([
            {"seq": 11, "method": "eval", "t0": 100.0, "t1": 100.25,
             "state": "done", "code": 0},
        ])
        t = c.timings()
        self.assertEqual(len(t), 1)
        self.assertAlmostEqual(t[0]["duration"], 0.25)
        self.assertEqual(t[0]["method"], "eval")

    def test_incomplete_entries_are_skipped(self):
        # A request still running has no t1; reporting it as duration 0
        # would be a measurement of nothing.
        c = self.FakeClient([
            {"seq": 11, "method": "eval", "t0": 1.0, "state": "running"},
            {"seq": 12, "method": "ping", "t0": 2.0, "t1": 2.5,
             "state": "done", "code": 0},
        ])
        t = c.timings()
        self.assertEqual([e["seq"] for e in t], [12])

    def test_timed_matches_its_own_request(self):
        # The duration must belong to THIS call, not to whatever else the
        # server happened to run.
        c = self.FakeClient([
            {"seq": 9, "method": "eval", "t0": 0.0, "t1": 9.0,
             "state": "done", "code": 0},     # older, must not be picked
            {"seq": 11, "method": "eval", "t0": 100.0, "t1": 100.5,
             "state": "done", "code": 0},
        ], seq=10)
        result, duration = c.timed("eval", {"chunk": "return 1"})
        self.assertEqual(result, "result-of-eval")
        self.assertAlmostEqual(duration, 0.5)

    def test_timed_reports_unknown_rather_than_guessing(self):
        # The journal is a 64-deep ring; a busy server ages entries out.
        # An absent entry is unknown, not zero.
        c = self.FakeClient([], seq=10)
        result, duration = c.timed("eval", {"chunk": "return 1"})
        self.assertEqual(result, "result-of-eval")
        self.assertIsNone(duration)
