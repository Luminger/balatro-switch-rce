"""Offline host-side FTP staging guard tests; no network connection."""
import pathlib
import sys
import unittest
from unittest import mock

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))
import deploy
import games as game_registry


class DeployTests(unittest.TestCase):
    def test_ftp_connects_to_launcher_port_not_default_21(self):
        with mock.patch.object(deploy.ftplib, "FTP") as constructor:
            ftp=deploy.connect_ftp("192.168.131.151")
            self.assertIs(ftp,constructor.return_value)
            ftp.connect.assert_called_once_with("192.168.131.151",5000)
            ftp.login.assert_called_once_with(user="nx",passwd="")
            ftp.set_pasv.assert_called_once_with(True)

    def test_fingerprint_matches_source(self):
        files=deploy.build.collect(game_registry.get("balatro"))
        expected,_,_,_=deploy.build.fingerprint(files)
        data={rel:path.read_bytes() for rel,path in files.items()}
        self.assertEqual(deploy.fingerprint_bytes(data),expected)

    def test_remote_path_listing_is_restricted(self):
        with mock.patch.object(deploy,"remote_eval",return_value="launcher/app.lua;conf.lua;main.lua"):
            self.assertEqual(deploy.remote_files("host"),
                             ["conf.lua","launcher/app.lua","main.lua"])
        with mock.patch.object(deploy,"remote_eval",return_value="../main.lua"):
            with self.assertRaises(RuntimeError):
                deploy.remote_files("host")

    def test_cleanup_requires_each_removal_and_save_commit(self):
        with mock.patch.object(deploy,"remote_eval",return_value="true,false|true"):
            with self.assertRaises(RuntimeError):
                deploy.remove_files("host",["launcher/obsolete.lua","workers/old.lua"])
        with mock.patch.object(deploy,"remote_eval",return_value="true,true|false"):
            with self.assertRaises(RuntimeError):
                deploy.remove_files("host",["launcher/obsolete.lua","workers/old.lua"])
        with mock.patch.object(deploy,"remote_eval",return_value="true,true|true") as call:
            deploy.remove_files("host",["launcher/obsolete.lua","workers/old.lua"])
            self.assertIn('love.filesystem.append("launcher_log.txt"',call.call_args.args[1])


if __name__ == "__main__":
    unittest.main()
