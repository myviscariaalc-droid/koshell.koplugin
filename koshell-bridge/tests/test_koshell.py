#!/usr/bin/env python3
"""Tests for the koshell CLI helper.

    python3 -m unittest tests.test_koshell -v     # from koshell-bridge/
"""

from __future__ import annotations

import io
import json
import os
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from unittest.mock import patch

BRIDGE_DIR = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(BRIDGE_DIR))

import importlib.util
import types

# Load koshell module via exec (since it has no .py extension)
koshell = types.ModuleType("koshell")
koshell_path = BRIDGE_DIR / "koshell"
with open(koshell_path, "r") as f:
    code = compile(f.read(), str(koshell_path), "exec")
# Set __file__ for the module so Path(__file__) works in the code
koshell.__dict__["__file__"] = str(koshell_path)
exec(code, koshell.__dict__)

# Load bridge module for building test servers
bridge_spec = importlib.util.spec_from_file_location("shell_bridge", BRIDGE_DIR / "shell_bridge.py")
bridge = importlib.util.module_from_spec(bridge_spec)
bridge_spec.loader.exec_module(bridge)


def config_for(directory: str, **overrides) -> dict:
    cfg = bridge.default_config()
    cfg.update({
        "cwd": directory,
        "allowed_dirs": [directory],
        "timeout": 10,
        "max_output_bytes": 4096,
        "audit_log": os.path.join(directory, "audit.jsonl"),
        "state_file": os.path.join(directory, "state.json"),
        "sessions_dir": os.path.join(directory, "sessions"),
    })
    cfg.update(overrides)
    return cfg


class KoshellConfigTests(unittest.TestCase):
    """Tests for the get_bridge_config function."""

    def test_get_bridge_config_functions_exist(self):
        """Verify the helper functions exist and are callable."""
        self.assertTrue(hasattr(koshell, "get_bridge_config"))
        self.assertTrue(callable(koshell.get_bridge_config))
        self.assertTrue(hasattr(koshell, "make_request"))
        self.assertTrue(callable(koshell.make_request))
        self.assertEqual(koshell.DEFAULT_PORT, 8788)


class KoshellHistoryTests(unittest.TestCase):
    """Tests for the history command."""

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.cfg = config_for(self._tmp.name)
        self._cfg_path = os.path.join(self._tmp.name, "test-config.json")
        with open(self._cfg_path, "w") as f:
            json.dump(self.cfg, f)
        resolved = bridge.resolve_token(self.cfg, "test-token", None)
        self.server = bridge.build_server(self.cfg, resolved, True, "127.0.0.1", 0)
        self.port = self.server.server_address[1]
        self.thread = threading.Thread(target=self.server.serve_forever,
                                       kwargs={"poll_interval": 0.05}, daemon=True)
        self.thread.start()

    def tearDown(self):
        self.server.shutdown()
        self.server.server_close()
        self.thread.join(timeout=5)
        self._tmp.cleanup()

    def _request(self, path, token="test-token"):
        import http.client
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=15)
        hdrs = {"Authorization": "Bearer " + token}
        conn.request("GET", path, headers=hdrs)
        response = conn.getresponse()
        data = response.read().decode("utf-8")
        try:
            parsed = json.loads(data)
        except json.JSONDecodeError:
            parsed = data
        conn.close()
        return response.status, parsed

    def test_history_returns_audit_entries(self):
        """History endpoint should return audit log entries."""
        # First make a request to create an audit entry
        self._request("/health")
        # Now get history
        status, payload = self._request("/history?limit=10")
        self.assertEqual(status, 200)
        self.assertIn("entries", payload)
        self.assertIsInstance(payload["entries"], list)


if __name__ == "__main__":
    unittest.main(verbosity=2)
