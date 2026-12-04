"""Image and history regressions that do not require network sockets."""
import base64
from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import agent_tools
import shell_bridge

PNG = b"\x89PNG\r\n\x1a\n" + b"test image bytes"


class ImageTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.cfg = shell_bridge.default_config()
        self.cfg.update(cwd=self.temp.name, allowed_dirs=[self.temp.name])
    def test_subfolder_files_do_not_change_the_starting_directory(self):
        target = Path(self.temp.name) / "projects" / "example" / "hello.txt"
        agent_tools.write_file(self.cfg, target.as_posix(), "hello", mode="create")
        self.assertEqual(agent_tools.read_file(self.cfg, target.as_posix())["content"], "hello")
        self.assertEqual(self.cfg["cwd"], self.temp.name)


class HistoryTests(unittest.TestCase):
    def test_all_chats_paginate_search_and_rename_without_deletion(self):
        with tempfile.TemporaryDirectory() as directory:
            store = shell_bridge.SessionStore(Path(directory))
            for i in range(140):
                _, error = store.save({"id": "chat-%03d" % i, "title": "Topic %d" % i, "transcript": []})
                self.assertIsNone(error)
            self.assertEqual(len(store.list()), 140)
            class Audit:
                def record(self, event):
                    pass
            handler = object.__new__(shell_bridge.BridgeHandler)
            handler.sessions = store
            handler.audit = Audit()
            handler._authorized = lambda: True
            output = []
            handler._send_json = lambda status, body: output.append((status, body))
            handler._error = lambda status, error: output.append((status, {"error": error}))
            handler._route = lambda: ("/sessions/list", {"offset": ["100"], "limit": ["100"]})
            handler.do_GET()
            self.assertEqual(len(output[-1][1]["sessions"]), 40)
            self.assertFalse(output[-1][1]["has_more"])
            handler._route = lambda: ("/sessions/rename", {})
            handler._body = lambda: ({"id": "chat-139", "title": "Storage diagnosis"}, None)
            handler.do_POST()
            self.assertEqual(output[-1][0], 200)
            handler._route = lambda: ("/sessions/list", {"q": ["storage"]})
            handler.do_GET()
            self.assertEqual(output[-1][1]["sessions"][0]["title"], "Storage diagnosis")
            self.assertEqual(len(store.list()), 140)
            handler._route = lambda: ("/sessions/read", {"id": ["../escape"]})
            handler.do_GET()
            self.assertEqual(output[-1][0], 400)


if __name__ == "__main__":
    unittest.main()
