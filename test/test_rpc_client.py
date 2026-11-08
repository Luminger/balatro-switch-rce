"""Offline tests for the JSON-RPC CLI (rpc.py). No network."""
import pathlib
import sys
import unittest
from unittest import mock

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))
import rpc


class CliTests(unittest.TestCase):
    def _run(self, argv):
        with mock.patch.object(sys, "argv", ["rpc.py"] + argv):
            import io as _io
            import contextlib
            out, err = _io.StringIO(), _io.StringIO()
            with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
                code = rpc.main()
        return code, out.getvalue(), err.getvalue()

    def test_eval_chunk_prints_string_result(self):
        client = mock.MagicMock()
        client.eval.return_value = "42"
        client.__enter__.return_value = client
        with mock.patch.object(rpc, "BlRpcClient", return_value=client):
            code, out, err = self._run(["127.0.0.1", "return 41+1"])
        self.assertEqual(code, 0)
        self.assertIn("42", out)
        client.eval.assert_called_once_with("return 41+1")

    def test_eval_non_string_result_is_json(self):
        client = mock.MagicMock()
        client.eval.return_value = {"a": [1, 2]}
        client.__enter__.return_value = client
        with mock.patch.object(rpc, "BlRpcClient", return_value=client):
            code, out, _ = self._run(["127.0.0.1", "return {}"])
        self.assertEqual(code, 0)
        self.assertIn('"a"', out)

    def test_load_mode(self):
        client = mock.MagicMock()
        client.load.return_value = {"loaded": "exp.mod", "digest": "x"}
        client.__enter__.return_value = client
        path = pathlib.Path("/tmp/whatever.lua")
        with mock.patch.object(pathlib.Path, "read_text", return_value="return {}"):
            with mock.patch.object(rpc, "BlRpcClient", return_value=client):
                code, out, _ = self._run(["127.0.0.1", "--file", str(path),
                                          "--as", "exp.mod"])
        self.assertEqual(code, 0)
        self.assertIn("exp.mod", out)
        client.load.assert_called_once_with("exp.mod", "return {}")

    def test_rpc_error_is_reported_with_data(self):
        client = mock.MagicMock()
        client.eval.side_effect = rpc.RpcError(101, "boom", {"traceback": "tb"})
        client.__enter__.return_value = client
        with mock.patch.object(rpc, "BlRpcClient", return_value=client):
            code, out, err = self._run(["127.0.0.1", "error('boom')"])
        self.assertEqual(code, 1)
        self.assertIn("rpc error 101", err)
        self.assertIn("traceback", err)

    def test_transport_error_never_resends(self):
        client = mock.MagicMock()
        client.eval.side_effect = rpc.RpcTransportError("recv: reset")
        client.__enter__.return_value = client
        with mock.patch.object(rpc, "BlRpcClient", return_value=client):
            code, out, err = self._run(["127.0.0.1", "return 1"])
        self.assertEqual(code, 2)
        self.assertIn("NOT re-sent", err)

    def test_os_relaunch_requires_both_acknowledgments(self):
        with mock.patch.object(rpc, "BlRpcClient") as ctor:
            with self.assertRaises(SystemExit):
                self._run(["127.0.0.1", "--os-relaunch"])
            ctor.assert_not_called()

    def test_os_relaunch_ack_path(self):
        client = mock.MagicMock()
        client.eval.return_value = "OS relaunch queued after RPC reply"
        client.__enter__.return_value = client
        with mock.patch.object(rpc, "BlRpcClient", return_value=client):
            code, out, err = self._run(["127.0.0.1", "--os-relaunch",
                                        "--allow-title-exit",
                                        "--allow-user-prompt"])
        self.assertEqual(code, 0)
        # Relaunch must be explicit about reaching MAIN: with RPC served
        # from a worker, BL is not in the evaluating VM at all, and the
        # default target is the serving state.
        client.eval.assert_called_once_with("return BL:scheduleRelaunch()",
                                            target="main")


if __name__ == "__main__":
    unittest.main()
