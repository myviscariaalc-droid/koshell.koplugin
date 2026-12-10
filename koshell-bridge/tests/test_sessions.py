#!/usr/bin/env python3
"""Tests for the bridge's session store: the reader's saved chats, kept here.

Standard library only, like the bridge itself:

    python3 tests/test_sessions.py -v

These run a real bridge on an ephemeral port and drive it over HTTP, so they
cover the wire format the KOReader plugin actually uses — including the one
that matters most: /sessions/read hands back ready-to-show text, never a
transcript the e-reader has to decode.
"""

from __future__ import annotations

import http.client
import importlib.util
import json
import os
import sys
import tempfile
import threading
import unittest
from pathlib import Path

BRIDGE_DIR = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(BRIDGE_DIR))

_spec = importlib.util.spec_from_file_location("shell_bridge", BRIDGE_DIR / "shell_bridge.py")
bridge = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(bridge)


def config_for(directory: str, **overrides) -> dict:
    cfg = bridge.default_config()
    cfg.update({
        "cwd": directory,
        "allowed_dirs": [directory],
        "state_file": os.path.join(directory, "state.json"),
        # Contained: the store lives inside this test's temporary directory.
        "sessions_dir": os.path.join(directory, "sessions"),
    })
    cfg.update(overrides)
    return cfg


class SessionsApiTest(unittest.TestCase):
    def setUp(self):
        self._directory = tempfile.TemporaryDirectory()
        self.addCleanup(self._directory.cleanup)
        cfg = config_for(self._directory.name)
        resolved = bridge.resolve_token(cfg, "test-token", None)
        self.server = bridge.build_server(cfg, resolved, True, "127.0.0.1", 0)
        thread = threading.Thread(target=self.server.serve_forever,
                                  kwargs={"poll_interval": 0.05}, daemon=True)
        thread.start()
        self.addCleanup(self.server.shutdown)
        self.addCleanup(self.server.server_close)
        self.port = self.server.server_address[1]

    def request(self, method, path, body=None, token="test-token"):
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=15)
        headers = {"Authorization": "Bearer " + token}
        payload = None
        if body is not None:
            payload = json.dumps(body)
            headers["Content-Type"] = "application/json"
        conn.request(method, path, payload, headers)
        response = conn.getresponse()
        raw = response.read().decode("utf-8")
        conn.close()
        return response.status, (json.loads(raw) if raw else {})

    def test_save_list_read_delete_round_trip(self):
        record = {
            "id": "20261024-150000",
            "title": "fix the disk",
            "started": "2026-10-24 15:00",
            "machine": "pibox as pi",
            "answer": "done",
            "state": "done",
            "usage": {"prompt": 10, "completion": 5, "cost": 0.01, "turns": 2},
            "transcript": [
                {"kind": "user", "text": "the disk is nearly full"},
                {"kind": "tool", "text": "run_shell: df -h -- done"},
                {"kind": "assistant", "text": "/ is 85% full"},
            ],
        }
        status, saved = self.request("POST", "/sessions/save", record)
        self.assertEqual(status, 200)
        self.assertEqual(saved.get("id"), "20261024-150000")

        status, listed = self.request("GET", "/sessions/list")
        self.assertEqual(status, 200)
        entries = listed.get("sessions", [])
        self.assertEqual(len(entries), 1)
        self.assertEqual(entries[0]["title"], "fix the disk")
        # Metadata only: the transcript itself never travels in a listing.
        self.assertNotIn("transcript", entries[0])
        self.assertNotIn("answer", entries[0])

        status, one = self.request("GET", "/sessions/read?id=20261024-150000")
        self.assertEqual(status, 200)
        self.assertIn("YOU\nthe disk is nearly full", one["text"])
        self.assertIn("> run_shell: df -h", one["text"])
        self.assertIn("KOSHELL\n/ is 85% full", one["text"])

        status, _ = self.request("POST", "/sessions/delete",
                                 {"id": "20261024-150000"})
        self.assertEqual(status, 200)
        status, _gone = self.request("GET", "/sessions/read?id=20261024-150000")
        self.assertEqual(status, 404)

    def test_delete_is_idempotent_and_rejects_late_mirrors(self):
        record = {"id": "reading-notes", "title": "Poetry", "transcript": []}
        self.assertEqual(self.request("POST", "/sessions/save", record)[0], 200)
        for _ in range(2):
            self.assertEqual(self.request("POST", "/sessions/delete", {"id": record["id"]})[0], 200)
        self.assertNotEqual(self.request("POST", "/sessions/save", record)[0], 200)
        self.assertEqual(self.request("GET", "/sessions/list")[1]["sessions"], [])

    def test_edit_and_undo_require_the_reviewed_file_version(self):
        path = Path(self._directory.name) / "notes.txt"
        path.write_text("First line.\n")
        args = {"path": "notes.txt", "find": "First", "replace": "Second"}
        status, preview = self.request("POST", "/files/preview-edit", args)
        self.assertEqual(status, 200)
        self.assertIn("+Second line.", preview["diff"])
        self.assertEqual(path.read_text(), "First line.\n")
        path.write_text("First line.\nMore notes.\n")
        self.assertNotEqual(self.request("POST", "/files/edit", dict(args, expected_revision=preview["revision"]))[0], 200)
        _, preview = self.request("POST", "/files/preview-edit", args)
        status, edit = self.request("POST", "/files/edit", dict(args, expected_revision=preview["revision"]))
        self.assertEqual(status, 200)
        undo = {"undo_id": edit["undo_id"]}
        _, preview = self.request("POST", "/files/undo-edit", undo)
        self.assertIn("+First line.", preview["diff"])
        path.write_text("Another edit.\n")
        status, _ = self.request("POST", "/files/undo-edit", dict(undo, expected_revision=preview["revision"]))
        self.assertNotEqual(status, 200)
        self.assertEqual(path.read_text(), "Another edit.\n")
        _, preview = self.request("POST", "/files/undo-edit", undo)
        self.assertIn("-Another edit.", preview["diff"])
        restore = dict(undo, expected_revision=preview["revision"])
        self.assertEqual(self.request("POST", "/files/undo-edit", restore)[0], 200)
        self.assertEqual(path.read_text(), "First line.\nMore notes.\n")
        self.assertNotEqual(self.request("POST", "/files/undo-edit", restore)[0], 200)

    def test_the_newest_part_is_what_a_long_chat_keeps(self):
        entries = [{"kind": "note", "text": "event %03d" % number}
                   for number in range(1, 2001)]
        status, _saved = self.request("POST", "/sessions/save", {
            "id": "long-one", "title": "long", "started": "x",
            "transcript": entries})
        self.assertEqual(status, 200)
        status, one = self.request("GET",
                                   "/sessions/read?id=long-one&max_chars=2000")
        self.assertEqual(status, 200)
        self.assertIn("event 2000", one["text"], "the newest end is kept")
        self.assertNotIn("event 001", one["text"],
                          "the oldest end is what is cut")

    def test_bad_ids_and_bodies_are_refused(self):
        status, _ = self.request("POST", "/sessions/save",
                                 {"id": "../escape", "transcript": []})
        self.assertEqual(status, 400)
        status, _ = self.request("GET", "/sessions/read")
        self.assertEqual(status, 400)
        status, _ = self.request("GET", "/sessions/read?id=missing")
        self.assertEqual(status, 404)

    def test_a_token_is_still_required(self):
        status, _ = self.request("GET", "/sessions/list", token="wrong")
        self.assertEqual(status, 401)

    def test_all_chats_are_retained(self):
        for number in range(45):
            status, _ = self.request("POST", "/sessions/save", {
                "id": "2026%04d" % number, "title": "s%d" % number,
                "started": "", "transcript": []})
            self.assertEqual(status, 200)
        status, listed = self.request("GET", "/sessions/list")
        entries = listed.get("sessions", [])
        self.assertEqual(len(entries), 45)
        self.assertEqual(entries[0]["id"], "20260044", "newest first")
        self.assertEqual(entries[-1]["id"], "20260000",
                         "the oldest chat is retained")


if __name__ == "__main__":
    unittest.main()
