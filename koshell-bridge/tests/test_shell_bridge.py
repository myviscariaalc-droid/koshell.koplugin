#!/usr/bin/env python3
"""Tests for the KOShell bridge.

Standard library only, like the bridge itself:

    python3 -m unittest discover -s tests -v     # from koshell-bridge/
    python3 tests/test_shell_bridge.py -v

The API tests run a real bridge on an ephemeral port and drive it over HTTP, so
they cover the wire format the KOReader plugin actually uses, not a mock of it.
"""

from __future__ import annotations

import contextlib
import http.client
import importlib.util
import io
import json
import os
import stat
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path
from unittest.mock import patch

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
        "timeout": 10,
        "max_output_bytes": 4096,
        "audit_log": os.path.join(directory, "audit.jsonl"),
        "state_file": os.path.join(directory, "state.json"),
        "sessions_dir": os.path.join(directory, "sessions"),
    })
    cfg.update(overrides)
    return cfg


@contextlib.contextmanager
def running_bridge(auth_required=True, token="test-token", **overrides):
    """A live bridge on an ephemeral port, with its own temporary directory."""
    with tempfile.TemporaryDirectory() as directory:
        cfg = config_for(directory, **overrides)
        resolved = bridge.resolve_token(cfg, token, None)
        server = bridge.build_server(cfg, resolved, auth_required, "127.0.0.1", 0)
        thread = threading.Thread(target=server.serve_forever,
                                  kwargs={"poll_interval": 0.05}, daemon=True)
        thread.start()
        try:
            yield server.server_address[1]
        finally:
            server.shutdown()
            server.server_close()
            thread.join(timeout=5)


class HttpMixin:
    def request(self, method, path, body=None, token="test-token", raw_body=None, headers=None):
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=15)
        hdrs = dict(headers or {})
        if token is not None:
            hdrs.setdefault("Authorization", "Bearer " + token)
        payload = raw_body
        if payload is None and body is not None:
            payload = json.dumps(body)
            hdrs.setdefault("Content-Type", "application/json")
        try:
            conn.request(method, path, body=payload, headers=hdrs)
            response = conn.getresponse()
            data = response.read()
        finally:
            conn.close()
        try:
            parsed = json.loads(data.decode("utf-8"))
        except (UnicodeDecodeError, json.JSONDecodeError):
            parsed = data.decode("utf-8", "replace")
        return response.status, parsed

    def run_command(self, command, **extra):
        body = {"command": command}
        body.update(extra)
        status, payload = self.request("POST", "/exec", body)
        self.assertEqual(status, 202, payload)
        return payload["job_id"]

    def wait_for(self, job_id, timeout=20):
        deadline = time.time() + timeout
        while time.time() < deadline:
            status, payload = self.request("GET", "/jobs/" + job_id)
            self.assertEqual(status, 200, payload)
            if not payload.get("running"):
                return payload
            time.sleep(0.05)
        self.fail("job " + job_id + " did not finish within " + str(timeout) + "s")


class TestStorageIsolationTests(HttpMixin, unittest.TestCase):
    def test_test_servers_preserve_ambient_settings_and_chats(self):
        with tempfile.TemporaryDirectory() as directory:
            state = Path(directory) / "saved-state.json"
            state.write_text(json.dumps({"search": {"provider": "tavily"},
                                         "cwd": directory}), encoding="utf-8")
            sessions = Path(directory) / "saved-sessions"
            sessions.mkdir()
            existing = sessions / "existing.json"
            existing.write_text(json.dumps({"id": "existing", "answer": "Keep this chat"}),
                                encoding="utf-8")
            before_state = state.read_bytes()
            before_sessions = {p.name: p.read_bytes() for p in sessions.iterdir()}
            with patch.dict(os.environ, {"KOSHELL_STATE_FILE": str(state),
                                         "KOSHELL_SESSIONS_DIR": str(sessions)}):
                with running_bridge() as self.port:
                    status, payload = self.request("POST", "/config/search",
                                                   {"provider": "duckduckgo"})
                    self.assertEqual(status, 200, payload)
                    self.assertTrue(payload["saved"])
                    status, payload = self.request("POST", "/sessions/save",
                                                   {"id": "test-chat", "transcript": []})
                    self.assertEqual(status, 200, payload)
                    status, payload = self.request("GET", "/sessions/list")
                    self.assertEqual(status, 200, payload)
                    self.assertEqual([entry["id"] for entry in payload["sessions"]],
                                     ["test-chat"])
            self.assertEqual(state.read_bytes(), before_state)
            self.assertEqual({p.name: p.read_bytes() for p in sessions.iterdir()},
                             before_sessions)


# ---------------------------------------------------------------------------
# Policy
# ---------------------------------------------------------------------------

class PolicyTests(unittest.TestCase):
    def setUp(self):
        self.cfg = bridge.default_config()

    def allowed(self, command, **overrides):
        return bridge.decide(command, dict(self.cfg, **overrides))[0]

    def test_ordinary_commands_are_allowed(self):
        for command in ["ls -la", "df -h", "grep -rn todo .", "python3 -c 'print(1)'"]:
            self.assertTrue(self.allowed(command), command)

    def test_empty_and_nul_are_refused(self):
        self.assertFalse(self.allowed(""))
        self.assertFalse(self.allowed("   "))
        self.assertFalse(self.allowed(None))
        self.assertFalse(self.allowed("echo hi\x00rm -rf /"))

    def test_hard_denied_commands(self):
        for command in ["rm -rf /", "rm -rf /*", "rm -rf ~",
                        "mkfs.ext4 /dev/sda1", "dd if=/dev/zero of=/dev/sda",
                        "shutdown -h now", "reboot", ":(){ :|:& };:",
                        "chmod -R 777 /", "> /etc/passwd", "userdel pi",
                        "rm /home/pi/.bash_history"]:
            allowed, reason = bridge.decide(command, self.cfg)
            self.assertFalse(allowed, command)
            self.assertIn("refuses", reason, command)

    def test_extra_whitespace_does_not_hide_a_command(self):
        self.assertFalse(self.allowed("rm    -rf     /"))

    def test_ordinary_deletes_are_not_hard_denied(self):
        # The guard-rails protect the machine, not a folder you meant to tidy.
        self.assertTrue(self.allowed("rm -rf /tmp/koshell-test-dir"))

    def test_sudo_needs_the_switch(self):
        self.assertFalse(self.allowed("sudo systemctl restart nginx"))
        self.assertFalse(self.allowed("ls && sudo -n true"))
        self.assertTrue(self.allowed("sudo -n true", allow_sudo=True))

    def test_network_commands_can_be_refused(self):
        self.assertTrue(self.allowed("curl https://example.com"))
        self.assertFalse(self.allowed("curl https://example.com", allow_network=False))
        self.assertFalse(self.allowed("ssh pi@10.0.0.9", allow_network=False))

    def test_deny_rules_block(self):
        cfg = bridge.default_config()
        cfg["deny"] = [r"\.ssh/", r"id_rsa"]
        self.assertFalse(bridge.decide("cat ~/.ssh/id_rsa", cfg)[0])
        self.assertTrue(bridge.decide("ls -la ~/notes", cfg)[0])

    def test_strict_mode_needs_an_allow_rule(self):
        strict = dict(self.cfg, mode="strict")
        self.assertTrue(bridge.decide("df -h", strict)[0])
        self.assertFalse(bridge.decide("rm -rf /tmp/x", strict)[0])
        self.assertFalse(bridge.decide("cargo build --release", strict)[0])
        self.assertTrue(bridge.decide("cargo build",
                                      dict(strict, allow=[r"^cargo build"]))[0])

    def test_unrestricted_drops_the_guard_rails(self):
        loose = dict(self.cfg, mode="unrestricted")
        self.assertTrue(bridge.decide("rm -rf /", loose)[0])

    def test_reasons_are_plain_sentences(self):
        allowed, reason = bridge.decide("sudo id", self.cfg)
        self.assertFalse(allowed)
        self.assertTrue(reason.endswith("allow_sudo is off"), reason)
        allowed, reason = bridge.decide("ls", self.cfg)
        self.assertTrue(allowed)
        self.assertTrue(reason.startswith("allowed"), reason)


class ConfigTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        environment = patch.dict(os.environ, {
            "KOSHELL_STATE_FILE": os.path.join(directory.name, "state.json"),
            "KOSHELL_SESSIONS_DIR": os.path.join(directory.name, "sessions"),
        })
        environment.start()
        self.addCleanup(environment.stop)

    def test_defaults_are_conservative(self):
        cfg = bridge.default_config()
        self.assertEqual(cfg["mode"], "denylist")
        self.assertFalse(cfg["allow_sudo"])
        self.assertTrue(cfg["allow_network"])
        self.assertEqual(cfg["shell_args"], ["-c"])
        self.assertEqual(cfg["timeout"], bridge.DEFAULT_TIMEOUT)

    def test_sample_policy_file_loads_without_complaints(self):
        sample = BRIDGE_DIR / "koshell-policy.json"
        self.assertTrue(sample.exists(), "the shipped policy file is missing")
        captured = io.StringIO()
        with contextlib.redirect_stderr(captured):
            cfg = bridge.load_config(str(sample))
        self.assertEqual(captured.getvalue(), "", "the sample policy file warned")
        self.assertEqual(cfg["deny"],
                         [r"\.ssh/", r"\.gnupg/", r"id_rsa", r"\.aws/credentials"])
        self.assertEqual(cfg["env"], {"TZ": "UTC"})
        self.assertTrue(os.path.isabs(cfg["cwd"]))
        self.assertEqual(cfg["allowed_dirs"], [os.path.realpath(os.path.expanduser("~"))])

    def test_search_policy_loads_provider_specific_keys_and_endpoint(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "policy.json"
            path.write_text(json.dumps({"search": {
                "provider": "tavily",
                "keys": {"tavily": "test-key"},
                "tavily_url": "https://example.com",
            }}), encoding="utf-8")
            settings = bridge.agent_tools.search_config(bridge.load_config(path))
            self.assertEqual(bridge.agent_tools.provider_key(settings, "tavily"), "test-key")
            self.assertEqual(settings["urls"]["tavily"], "https://example.com")

    def test_unauthenticated_server_requires_a_loopback_bind(self):
        with patch.object(bridge, "build_server") as build:
            code = bridge.main(["--no-auth", "--host", "0.0.0.0"])
        self.assertEqual(code, 2)
        build.assert_not_called()

    def test_underscore_keys_are_comments(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "policy.json"
            path.write_text(json.dumps({"_note": "hello", "mode": "strict",
                                        "cwd": directory}), encoding="utf-8")
            captured = io.StringIO()
            with contextlib.redirect_stderr(captured):
                cfg = bridge.load_config(str(path))
            self.assertEqual(captured.getvalue(), "")
            self.assertEqual(cfg["mode"], "strict")

    def test_unknown_keys_are_reported_and_ignored(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "policy.json"
            path.write_text(json.dumps({"modde": "strict", "cwd": directory}),
                            encoding="utf-8")
            captured = io.StringIO()
            with contextlib.redirect_stderr(captured):
                bridge.load_config(str(path))
            self.assertIn("unknown config key: modde", captured.getvalue())

    def test_bad_mode_is_refused(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "policy.json"
            path.write_text(json.dumps({"mode": "yolo"}), encoding="utf-8")
            with self.assertRaises(SystemExit):
                bridge.load_config(str(path))

    def test_missing_or_broken_file_is_refused(self):
        with self.assertRaises(SystemExit):
            bridge.load_config("/nonexistent/koshell-policy.json")
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "policy.json"
            path.write_text("{not json", encoding="utf-8")
            with self.assertRaises(SystemExit):
                bridge.load_config(str(path))

    def test_quoted_false_flags_are_refused_not_enabled(self):
        # bool("false") is True: a quoted flag must never switch sudo,
        # unrestricted mode or private fetching on.
        for flag in ("allow_sudo", "allow_unrestricted", "fetch_allow_private"):
            with tempfile.TemporaryDirectory() as directory:
                path = Path(directory) / "policy.json"
                path.write_text(json.dumps({flag: "false", "cwd": directory}),
                                encoding="utf-8")
                with self.assertRaises(SystemExit, msg=flag):
                    bridge.load_config(str(path))

    def test_bad_policy_shapes_are_refused_at_load(self):
        for payload in ({"allowed_dirs": "/tmp"},
                        {"deny": ["[unclosed"]},
                        {"env": ["TZ=UTC"]}):
            with tempfile.TemporaryDirectory() as directory:
                path = Path(directory) / "policy.json"
                payload = dict(payload, cwd=directory)
                path.write_text(json.dumps(payload), encoding="utf-8")
                with self.assertRaises(SystemExit, msg=str(payload)):
                    bridge.load_config(str(path))

    def test_a_nonsense_policy_timeout_falls_back_to_the_default(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "policy.json"
            path.write_text(json.dumps({"timeout": "abc", "cwd": directory}),
                            encoding="utf-8")
            cfg = bridge.load_config(str(path))
            self.assertEqual(cfg["timeout"], bridge.DEFAULT_TIMEOUT)

    def test_cwd_is_added_to_allowed_dirs(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "policy.json"
            path.write_text(json.dumps({"cwd": directory, "allowed_dirs": ["/tmp"]}),
                            encoding="utf-8")
            cfg = bridge.load_config(str(path))
            self.assertIn(os.path.realpath(directory), cfg["allowed_dirs"])

    def test_timeout_is_clamped(self):
        cfg = bridge.default_config()
        self.assertEqual(bridge.clamp_timeout(0, cfg), bridge.MIN_TIMEOUT)
        self.assertEqual(bridge.clamp_timeout(10 ** 9, cfg), bridge.MAX_TIMEOUT)
        self.assertEqual(bridge.clamp_timeout("nonsense", cfg), cfg["timeout"])
        self.assertEqual(bridge.clamp_timeout(45, cfg), 45)

    def test_cwd_must_stay_inside_an_allowed_directory(self):
        with tempfile.TemporaryDirectory() as directory:
            cfg = config_for(directory)
            nested = os.path.join(directory, "sub")
            os.mkdir(nested)
            self.assertEqual(bridge.resolve_cwd(None, cfg), (directory, None))
            self.assertEqual(bridge.resolve_cwd(nested, cfg), (os.path.realpath(nested), None))
            self.assertEqual(bridge.resolve_cwd("sub", cfg), (os.path.realpath(nested), None))
            self.assertIsNotNone(bridge.resolve_cwd(17, cfg)[1])
            outside, error = bridge.resolve_cwd("/etc", cfg)
            self.assertIsNone(outside)
            self.assertIn("outside the directories", error)
            missing, error = bridge.resolve_cwd(os.path.join(directory, "ghost"), cfg)
            self.assertIsNone(missing)
            self.assertIn("does not exist", error)

    def test_a_second_allowed_directory_is_honoured(self):
        with tempfile.TemporaryDirectory() as directory:
            with tempfile.TemporaryDirectory() as other:
                cfg = config_for(directory)
                cfg["allowed_dirs"] = [directory, other]
                self.assertEqual(bridge.resolve_cwd(other, cfg), (bridge.os.path.realpath(other), None))

    def test_env_is_minimal_and_predictable(self):
        env = bridge.build_env(bridge.default_config())
        self.assertIn("PATH", env)
        self.assertEqual(env["TERM"], "dumb")
        self.assertNotIn("KOSHELL_SECRET", env)

    def test_env_overrides_from_config(self):
        cfg = bridge.default_config()
        cfg["env"] = {"MY_VAR": "1", "TERM": "xterm"}
        env = bridge.build_env(cfg)
        self.assertEqual(env["MY_VAR"], "1")
        self.assertEqual(env["TERM"], "xterm")


class TokenTests(unittest.TestCase):
    def test_precedence(self):
        cfg = bridge.default_config()
        cfg["token"] = "from-file"
        self.assertEqual(bridge.resolve_token(cfg, "from-cli", None), "from-cli")
        self.assertEqual(bridge.resolve_token(cfg, None, None), "from-file")
        os.environ["KOSHELL_TOKEN"] = "from-env"
        try:
            self.assertEqual(bridge.resolve_token(cfg, None, None), "from-env")
        finally:
            del os.environ["KOSHELL_TOKEN"]

    def test_token_file(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "token"
            path.write_text("  secret-value\n", encoding="utf-8")
            self.assertEqual(bridge.read_token_file(str(path)), "secret-value")
            path.write_text("\n", encoding="utf-8")
            with self.assertRaises(SystemExit):
                bridge.read_token_file(str(path))
        with self.assertRaises(SystemExit):
            bridge.read_token_file("/nonexistent/token")


# ---------------------------------------------------------------------------
# HTTP API
# ---------------------------------------------------------------------------

class JobStatusTests(unittest.TestCase):
    def test_result_keeps_one_status_when_a_job_finishes_during_output_read(self):
        with tempfile.TemporaryDirectory() as directory:
            cfg = config_for(directory)
            manager = bridge.JobManager(cfg, bridge.AuditLog(cfg["audit_log"]))
            job = manager.create("echo done", "", directory, 10)
            self.addCleanup(manager._remove_output, job)
            with job.lock:
                job.status = "running"

            def finish_during_read(*_args):
                with job.lock:
                    job.exit_code = 0
                    job.status = "completed"
                return "", 0, False

            with patch.object(manager, "read_output", side_effect=finish_during_read):
                in_progress = manager.result(job)
            self.assertEqual(in_progress["status"], "running")
            self.assertTrue(in_progress["running"])
            self.assertIsNone(in_progress["exit_code"])

            completed = manager.result(job)
            self.assertEqual(completed["status"], "completed")
            self.assertFalse(completed["running"])
            self.assertEqual(completed["exit_code"], 0)


class ApiTests(HttpMixin, unittest.TestCase):
    """Each test gets its own live bridge on an ephemeral port."""

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.cfg = config_for(self._tmp.name)
        server = bridge.build_server(self.cfg, "test-token", True, "127.0.0.1", 0)
        self.server = server
        self.port = server.server_address[1]
        self.thread = threading.Thread(target=server.serve_forever,
                                       kwargs={"poll_interval": 0.05}, daemon=True)
        self.thread.start()

    def tearDown(self):
        self.server.shutdown()
        self.server.server_close()
        self.thread.join(timeout=5)
        self._tmp.cleanup()

    def test_health_describes_the_machine(self):
        status, payload = self.request("GET", "/health")
        self.assertEqual(status, 200)
        self.assertEqual(payload["server"], "KOShell bridge")
        self.assertEqual(payload["version"], bridge.VERSION)
        self.assertEqual(payload["mode"], "denylist")
        self.assertEqual(payload["cwd"], self._tmp.name)
        self.assertTrue(payload["auth_required"])
        self.assertIn("uid", payload)
        self.assertIn("host", payload)
        self.assertFalse(payload["allow_sudo"])

    def test_policy_is_readable(self):
        status, payload = self.request("GET", "/policy")
        self.assertEqual(status, 200)
        self.assertEqual(payload["mode"], "denylist")
        self.assertTrue(payload["allow"])
        self.assertTrue(any("rm" in rule["pattern"] for rule in payload["hard_deny"]))
        self.assertEqual(payload["timeout"], 10)

    def test_a_token_is_required(self):
        status, payload = self.request("GET", "/health", token=None)
        self.assertEqual(status, 401)
        self.assertIn("token", payload["error"])
        status, payload = self.request("GET", "/health", token="wrong")
        self.assertEqual(status, 401)
        status, payload = self.request("GET", "/health", token=None,
                                       headers={"X-KOShell-Token": "test-token"})
        self.assertEqual(status, 200)
        status, payload = self.request("POST", "/exec", {"command": "ls"}, token=None)
        self.assertEqual(status, 401)

    def test_unknown_endpoints_and_methods(self):
        status, payload = self.request("GET", "/nope")
        self.assertEqual(status, 404)
        status, payload = self.request("PUT", "/exec", {"command": "ls"})
        self.assertEqual(status, 405)

    def test_a_command_runs_and_reports_its_output(self):
        job_id = self.run_command("echo hello; echo oops >&2", purpose="say hello")
        result = self.wait_for(job_id)
        self.assertEqual(result["status"], "completed")
        self.assertEqual(result["exit_code"], 0)
        self.assertEqual(result["stdout"], "hello\n")
        self.assertEqual(result["stderr"], "oops\n")
        self.assertFalse(result["stdout_truncated"])
        self.assertEqual(result["purpose"], "say hello")
        self.assertEqual(result["cwd"], self._tmp.name)
        self.assertGreaterEqual(result["duration"], 0)

    def test_a_failing_command_reports_its_exit_code(self):
        job_id = self.run_command("exit 3")
        result = self.wait_for(job_id)
        self.assertEqual(result["status"], "failed")
        self.assertEqual(result["exit_code"], 3)

    def test_the_working_directory_is_used(self):
        job_id = self.run_command("pwd")
        self.assertEqual(self.wait_for(job_id)["stdout"].strip(),
                         os.path.realpath(self._tmp.name))

    def test_output_is_incremental(self):
        job_id = self.run_command("printf 'abcdefghij'")
        first = self.wait_for(job_id)
        offset = first["stdout_next"]
        self.assertEqual(first["stdout"], "abcdefghij")
        status, payload = self.request("GET", "/jobs/" + job_id + "?stdout_since=" + str(offset))
        self.assertEqual(status, 200)
        self.assertEqual(payload["stdout"], "")

    def test_long_output_is_cut_and_says_so(self):
        job_id = self.run_command("yes 0123456789 | head -n 1000")
        result = self.wait_for(job_id)
        self.assertTrue(result["stdout_truncated"])
        self.assertIn("more bytes were not shown", result["stdout"])
        self.assertLessEqual(len(result["stdout"]), self.cfg["max_output_bytes"] + 80)

    def test_a_denied_command_never_runs(self):
        marker = os.path.join(self._tmp.name, "should-not-exist")
        status, payload = self.request("POST", "/exec",
                                       {"command": "sudo touch " + marker})
        self.assertEqual(status, 403)
        self.assertIn("privilege escalation", payload["error"])
        self.assertFalse(os.path.exists(marker))

    def test_a_directory_outside_the_allowed_ones_is_refused(self):
        status, payload = self.request("POST", "/exec", {"command": "ls", "cwd": "/etc"})
        self.assertEqual(status, 400)
        self.assertIn("outside the directories", payload["error"])

    def test_malformed_bodies_are_refused(self):
        status, payload = self.request("POST", "/exec", raw_body="{oops",
                                       headers={"Content-Type": "application/json"})
        self.assertEqual(status, 400)
        self.assertIn("JSON", payload["error"])
        status, payload = self.request("POST", "/exec", raw_body="[1,2,3]",
                                       headers={"Content-Type": "application/json"})
        self.assertEqual(status, 400)
        self.assertIn("JSON object", payload["error"])
        status, payload = self.request("POST", "/exec", {})
        self.assertEqual(status, 403)
        self.assertIn("empty", payload["error"])

    def test_a_timeout_stops_the_command(self):
        job_id = self.run_command("sleep 30", timeout=1)
        started = time.time()
        result = self.wait_for(job_id, timeout=20)
        self.assertEqual(result["status"], "timeout")
        self.assertIn("timeout", result["error"])
        self.assertLess(time.time() - started, 15)

    def test_a_running_command_can_be_stopped(self):
        job_id = self.run_command("sleep 30")
        self.assertTrue(self.server.jobs.get(job_id) is not None)
        status, payload = self.request("POST", "/jobs/" + job_id + "/kill", {})
        self.assertEqual(status, 200)
        self.assertTrue(payload["killed"])
        result = self.wait_for(job_id)
        self.assertEqual(result["status"], "killed")
        self.assertIn("stopped on request", result["error"])
        status, payload = self.request("POST", "/jobs/" + job_id + "/kill", {})
        self.assertEqual(status, 409)

    def test_killing_an_unknown_job_is_a_404(self):
        status, payload = self.request("POST", "/jobs/deadbeef/kill", {})
        self.assertEqual(status, 404)
        status, payload = self.request("GET", "/jobs/deadbeef")
        self.assertEqual(status, 404)
        self.assertIn("no job with that id", payload["error"])

    def test_jobs_are_listed_newest_first(self):
        first = self.run_command("echo one")
        second = self.run_command("echo two")
        self.wait_for(second)
        status, payload = self.request("GET", "/jobs?limit=10")
        self.assertEqual(status, 200)
        ids = [job["id"] for job in payload["jobs"]]
        self.assertIn(first, ids)
        self.assertEqual(ids[0], second)

    def test_history_records_every_decision(self):
        self.wait_for(self.run_command("echo recorded", purpose="keep a record"))
        self.request("POST", "/exec", {"command": "sudo ls"})
        status, payload = self.request("GET", "/history?limit=20")
        self.assertEqual(status, 200)
        entries = payload["entries"]
        allowed = [e for e in entries if e["event"] == "exec_request" and e["decision"] == "allowed"]
        denied = [e for e in entries if e["event"] == "exec_request" and e["decision"] == "denied"]
        self.assertTrue(any(e["command"] == "echo recorded" for e in allowed))
        self.assertTrue(any(e["command"] == "sudo ls" for e in denied))
        self.assertTrue(any(e["event"] == "exec_finished" for e in entries))

    def test_the_audit_log_is_written_to_disk(self):
        self.wait_for(self.run_command("echo audited"))
        path = Path(self.cfg["audit_log"])
        self.assertTrue(path.exists())
        lines = [json.loads(line) for line in path.read_text(encoding="utf-8").splitlines()]
        self.assertTrue(any(entry.get("command") == "echo audited" for entry in lines))
        self.assertTrue(all("time" in entry for entry in lines))

    def test_commands_may_run_concurrently(self):
        # Commands run in parallel up to max_concurrent_jobs (4 by default).
        with running_bridge(timeout=30) as port:
            self.port = port
            busy = self.run_command("sleep 5")
            status, payload = self.request("POST", "/exec", {"command": "echo later"})
            self.assertEqual(status, 202, payload)
            self.assertIn("job_id", payload)
            self.request("POST", "/jobs/" + busy + "/kill", {})

    # -- files ------------------------------------------------------------
    def test_incomplete_file_writes_and_edits_preserve_content_over_http(self):
        status, _ = self.request("POST", "/files/write", {"path": "kept.txt", "content": "keep this text"})
        self.assertEqual(status, 200)
        for route, payload in (
            ("/files/write", {"path": "kept.txt"}),
            ("/files/write", {"path": "kept.txt", "content": None}),
            ("/files/write", {"path": "kept.txt", "content": 17}),
            ("/files/write", {"path": "kept.txt", "content": "new", "mode": 17}),
            ("/files/edit", {"path": "kept.txt", "find": "this "}),
            ("/files/edit", {"path": "kept.txt", "find": "this ", "replace": None}),
            ("/files/edit", {"path": "kept.txt", "find": 17, "replace": "new"}),
        ):
            with self.subTest(route=route, payload=payload):
                status, reply = self.request("POST", route, payload)
                self.assertEqual(status, 400, reply)
                self.assertIn("error", reply)
                status, content = self.request("POST", "/files/read", {"path": "kept.txt"})
                self.assertEqual(status, 200)
                self.assertEqual(content["content"], "keep this text")
        status, _ = self.request("POST", "/files/edit", {"path": "kept.txt", "find": "this ", "replace": ""})
        self.assertEqual(status, 200)
        status, content = self.request("POST", "/files/read", {"path": "kept.txt"})
        self.assertEqual(content["content"], "keep text")
        status, _ = self.request("POST", "/files/write", {"path": "kept.txt", "content": ""})
        self.assertEqual(status, 200)

    def test_files_can_be_written_read_and_listed_over_http(self):
        status, payload = self.request("POST", "/files/write", {
            "path": "app/main.lua", "content": "return {}\n", "mode": "create"})
        self.assertEqual(status, 200, payload)
        self.assertTrue(payload["created"])

        status, payload = self.request("POST", "/files/read", {"path": "app/main.lua"})
        self.assertEqual(status, 200)
        self.assertEqual(payload["content"], "return {}\n")

        status, payload = self.request("POST", "/files/list", {"path": ".", "recursive": True})
        self.assertEqual(status, 200)
        self.assertIn("app/main.lua", [entry["path"] for entry in payload["entries"]])

    def test_a_file_can_be_downloaded_to_the_e_reader(self):
        self.request("POST", "/files/write", {
            "path": "book.epub", "content": "binary-ish book bytes", "mode": "create"})
        # Written via the API as text; the download streams the same bytes back.
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=15)
        try:
            conn.request("GET", "/files/download?path=book.epub",
                         headers={"Authorization": "Bearer test-token"})
            response = conn.getresponse()
            data = response.read()
        finally:
            conn.close()
        self.assertEqual(response.status, 200, data)
        self.assertEqual(data, b"binary-ish book bytes")
        self.assertEqual(int(response.getheader("Content-Length")), len(data))
        self.assertIn("filename=\"book.epub\"", response.getheader("Content-Disposition"))

    def test_a_download_outside_the_limits_and_over_the_cap_is_refused(self):
        status, payload = self.request("GET", "/files/download?path=/etc/passwd")
        self.assertEqual(status, 400)
        self.assertIn("outside the directories", payload["error"])
        status, payload = self.request("POST", "/files/download", {"path": "nope.txt"})
        self.assertEqual(status, 400)
        self.assertIn("no file", payload["error"])

    def test_a_unicode_download_keeps_its_filename(self):
        from urllib.parse import quote

        name = "新しい本.epub"
        (Path(self._tmp.name) / name).write_bytes(b"example book")
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=15)
        try:
            conn.request("GET", "/files/download?path=" + quote(name),
                         headers={"Authorization": "Bearer test-token"})
            response = conn.getresponse()
            self.assertEqual(response.status, 200)
            self.assertIn("filename*=UTF-8''" + quote(name),
                          response.getheader("Content-Disposition"))
            self.assertEqual(response.read(), b"example book")
        finally:
            conn.close()

    def test_files_can_be_edited_over_http(self):
        self.request("POST", "/files/write", {"path": "a.txt", "content": "old value"})
        status, payload = self.request("POST", "/files/edit",
                                       {"path": "a.txt", "find": "old", "replace": "new"})
        self.assertEqual(status, 200)
        self.assertEqual(payload["replacements"], 1)
        status, payload = self.request("POST", "/files/read", {"path": "a.txt"})
        self.assertEqual(payload["content"], "new value")

    def test_file_search_over_http(self):
        self.request("POST", "/files/write", {"path": "b.txt", "content": "find me here"})
        status, payload = self.request("POST", "/files/search", {"pattern": "find me"})
        self.assertEqual(status, 200)
        self.assertEqual(payload["count"], 1)
        self.assertEqual(payload["hits"][0]["path"], "b.txt")

    def test_a_file_request_outside_the_working_area_is_refused(self):
        status, payload = self.request("POST", "/files/read", {"path": "/etc/passwd"})
        self.assertEqual(status, 400)
        self.assertIn("outside the directories", payload["error"])

    def test_removing_files_is_off_by_default(self):
        self.request("POST", "/files/write", {"path": "c.txt", "content": "x"})
        status, payload = self.request("POST", "/files/remove", {"path": "c.txt"})
        self.assertEqual(status, 400)
        self.assertIn("refuses deletions", payload["error"])
        self.assertTrue(os.path.exists(os.path.join(self._tmp.name, "c.txt")))

    def test_file_work_is_audited_without_storing_contents(self):
        self.request("POST", "/files/write", {"path": "d.txt", "content": "secret contents"})
        status, payload = self.request("GET", "/history?limit=20")
        writes = [entry for entry in payload["entries"] if entry["event"] == "files_write"]
        self.assertTrue(writes)
        self.assertIn("d.txt", writes[-1]["request"])
        self.assertNotIn("secret contents", json.dumps(writes))

    def test_the_policy_reports_the_capabilities(self):
        status, payload = self.request("GET", "/policy")
        self.assertEqual(status, 200)
        self.assertTrue(payload["allow_writes"])
        self.assertFalse(payload["allow_remove"])
        self.assertTrue(payload["allow_fetch"])
        self.assertFalse(payload["fetch_allow_private"])
        self.assertEqual(payload["search"]["provider"], "none")
        self.assertIn("max_read_bytes", payload)

    def test_project_zip_returns_a_zip_of_a_directory(self):
        import zipfile
        # Create a test file in a subdirectory
        self.request("POST", "/files/write", {"path": "subdir/test.txt", "content": "hello world"})
        # Request the zip - need to handle binary response
        import http.client
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=15)
        hdrs = {"Authorization": "Bearer test-token"}
        conn.request("GET", "/project/zip?path=.", headers=hdrs)
        response = conn.getresponse()
        data = response.read()
        conn.close()
        self.assertEqual(response.status, 200)
        # The response should be a zip file
        buffer = io.BytesIO(data)
        with zipfile.ZipFile(buffer, 'r') as z:
            names = z.namelist()
            self.assertIn("subdir/test.txt", names)

    def test_project_zip_can_zip_a_single_file(self):
        import zipfile
        # Create a test file
        self.request("POST", "/files/write", {"path": "single.txt", "content": "single file content"})
        # Request the zip for just this file
        import http.client
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=15)
        hdrs = {"Authorization": "Bearer test-token"}
        conn.request("GET", "/project/zip?path=single.txt", headers=hdrs)
        response = conn.getresponse()
        data = response.read()
        conn.close()
        self.assertEqual(response.status, 200)
        # The response should be a zip file
        buffer = io.BytesIO(data)
        with zipfile.ZipFile(buffer, 'r') as z:
            names = z.namelist()
            self.assertIn("single.txt", names)

    def test_project_zip_reports_when_it_exceeds_the_download_cap(self):
        with patch.dict(self.cfg, {"max_download_bytes": 1024}):
            (Path(self._tmp.name) / "large.txt").write_text("x" * 2048, encoding="utf-8")
            status, payload = self.request("GET", "/project/zip?path=large.txt")
        self.assertEqual(status, 400)
        self.assertIn("download limit", payload["error"])

    # -- web --------------------------------------------------------------
    def test_web_search_without_a_provider_explains_itself(self):
        status, payload = self.request("POST", "/search", {"query": "anything"})
        self.assertEqual(status, 400)
        self.assertIn("no search provider", payload["error"])

    def test_fetching_the_bridge_itself_is_refused(self):
        status, payload = self.request("POST", "/fetch", {"url": "http://127.0.0.1/health"})
        self.assertEqual(status, 400)
        self.assertIn("own network", payload["error"])

    # -- search settings from the reader ---------------------------------
    def test_search_settings_can_be_changed_from_the_reader(self):
        status, payload = self.request("POST", "/config/search",
                                      {"provider": "tavily",
                                       "api_key": "tvly-reader-typed",
                                       "max_results": 5})
        self.assertEqual(status, 200, payload)
        self.assertEqual(payload["search"]["provider"], "tavily")
        self.assertTrue(payload["search"]["has_key"])
        self.assertNotIn("tvly-reader-typed", json.dumps(payload),
                         "the key must never travel back to the reader")
        self.assertEqual(payload["search"]["max_results"], 5)
        self.assertIn("provider", payload["changed"])
        self.assertIn("api_key", payload["changed"])
        self.assertTrue(payload["saved"])

        status, payload = self.request("GET", "/policy")
        self.assertEqual(status, 200)
        self.assertEqual(payload["search"]["provider"], "tavily")
        self.assertTrue(payload["search"]["has_key"])

    def test_a_search_key_typed_for_a_provider_lands_in_that_providers_slot(self):
        self.request("POST", "/config/search", {"provider": "brave"})
        status, payload = self.request("POST", "/config/search",
                                      {"api_key": "BSA-reader"})
        self.assertEqual(status, 200, payload)
        self.assertTrue(payload["search"]["has_key"])

    def test_bad_search_settings_are_refused_with_a_reason(self):
        status, payload = self.request("POST", "/config/search", {"provider": "ask"})
        self.assertEqual(status, 400)
        self.assertIn("search.provider", payload["error"])

        status, payload = self.request("POST", "/config/search", {"max_results": "many"})
        self.assertEqual(status, 400)
        self.assertIn("max_results", payload["error"])

        status, _ = self.request("POST", "/config/search",
                                 {"provider": "brave", "max_results": "many"})
        self.assertEqual(status, 400)
        _, policy = self.request("GET", "/policy")
        self.assertEqual(policy["search"]["provider"], "none")

        status, payload = self.request("POST", "/config/search", {})
        self.assertEqual(status, 400)
        self.assertIn("nothing to change", payload["error"])

    def test_search_settings_survive_a_restart_when_they_can_be_saved(self):
        state = self.cfg["state_file"]
        self.request("POST", "/config/search",
                     {"provider": "searxng", "searxng_url": "http://x:8888"})
        self.assertTrue(Path(state).exists(),
                         "the bridge should have written its state file")
        text = json.loads(Path(state).read_text(encoding="utf-8"))
        self.assertEqual(text["search"]["provider"], "searxng")
        # A fresh bridge built from that state file (restart) keeps them.
        fresh = config_for(self._tmp.name)
        bridge.load_state(fresh)
        self.assertEqual(bridge.agent_tools.search_config(fresh)["provider"],
                         "searxng")

    def test_a_failed_save_is_reported_as_run_only(self):
        # A state file that cannot be written: a directory sitting in its place.
        blocked = os.path.join(self._tmp.name, "blocked-state.json")
        os.mkdir(blocked)
        with patch.dict(self.cfg, {"state_file": blocked}):
            status, payload = self.request("POST", "/config/search",
                                          {"provider": "duckduckgo"})
            self.assertEqual(status, 200, payload)
            self.assertFalse(payload["saved"])
            self.assertIn("run only", payload["note"])
            # The change still took effect for this run.
            status, payload = self.request("GET", "/policy")
            self.assertEqual(payload["search"]["provider"], "duckduckgo")

    def test_the_state_file_holds_only_what_the_reader_set(self):
        state = os.path.join(self._tmp.name, "state2.json")
        with patch.dict(self.cfg, {"state_file": state}):
            self.request("POST", "/config/search", {"provider": "tavily",
                                                    "api_key": "tvly-secret"})
            text = json.loads(Path(state).read_text(encoding="utf-8"))
            self.assertEqual(sorted(text.keys()), ["cwd", "search"],
                             "the search block and the working directory are the only "
                             "things the reader sets; the rest is the policy file's")
            self.assertEqual(text["search"]["keys"]["tavily"], "tvly-secret")
            self.assertEqual(text["search"]["api_key"], "")
            mode = stat.S_IMODE(os.stat(state).st_mode)
            self.assertEqual(mode, 0o600, "the state file holds a key; 0600 it is")


# ---------------------------------------------------------------------------
# The working directory: browsing for one, and choosing one
# ---------------------------------------------------------------------------

class WorkspaceTests(HttpMixin, unittest.TestCase):
    """The reader picks the folder the AI works in, so a session can be a
    project: a website, a plugin, an app. The policy still decides what is
    reachable, and a folder the operator stops allowing cannot come back."""

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.root = os.path.realpath(self._tmp.name)
        for name in ("website", "plugin", "notes"):
            os.mkdir(os.path.join(self.root, name))
        os.mkdir(os.path.join(self.root, "website", "assets"))
        os.mkdir(os.path.join(self.root, ".git"))
        Path(os.path.join(self.root, "README.md")).write_text("hi\n", encoding="utf-8")
        self._ctx = running_bridge(cwd=self.root, allowed_dirs=[self.root],
                                   state_file=os.path.join(self.root, "state.json"))
        self.port = self._ctx.__enter__()

    def tearDown(self):
        self._ctx.__exit__(None, None, None)
        self._tmp.cleanup()

    def test_the_picker_is_offered_the_directories_and_nothing_else(self):
        status, payload = self.request("GET", "/dirs")
        self.assertEqual(status, 200, payload)
        self.assertEqual(payload["path"], self.root)
        self.assertEqual([entry["name"] for entry in payload["dirs"]],
                         ["notes", "plugin", "website"],
                         "directories are listed, files are not, and hidden "
                         "folders wait to be asked for")
        self.assertTrue(payload["is_workspace"], "this is where the AI works now")
        self.assertIsNone(payload["parent"], "the top of the bridge's world has no way up")
        self.assertEqual(payload["allowed_dirs"], [self.root])

    def test_hidden_folders_appear_when_asked_for(self):
        status, payload = self.request("GET", "/dirs?hidden=1")
        self.assertEqual(status, 200, payload)
        self.assertIn(".git", [entry["name"] for entry in payload["dirs"]])

    def test_browsing_down_offers_the_way_back_up(self):
        status, payload = self.request("GET", "/dirs?path=" + self.root + "/website")
        self.assertEqual(status, 200, payload)
        self.assertEqual(payload["parent"], self.root, "the way back up is offered")
        self.assertEqual([entry["name"] for entry in payload["dirs"]], ["assets"])
        self.assertFalse(payload["is_workspace"])

    def test_a_directory_outside_the_policy_is_refused_in_words(self):
        outside = tempfile.mkdtemp()
        try:
            status, payload = self.request("GET", "/dirs?path=" + outside)
            self.assertEqual(status, 400)
            self.assertIn("outside the directories", payload["error"])
        finally:
            os.rmdir(outside)

    def test_a_link_that_leaves_the_bridge_is_simply_not_offered(self):
        outside = tempfile.mkdtemp()
        try:
            os.symlink(outside, os.path.join(self.root, "escape"))
            status, payload = self.request("GET", "/dirs")
            self.assertEqual(status, 200, payload)
            self.assertNotIn("escape", [entry["name"] for entry in payload["dirs"]],
                             "a symlink out of the allowed roots is never a choice")
            self.assertGreaterEqual(payload["skipped"], 1,
                                    "and the screen can say something was left out")
        finally:
            os.rmdir(outside)

    def test_choosing_a_project_directory_changes_where_commands_run(self):
        status, payload = self.request("POST", "/config/workspace",
                                       {"cwd": os.path.join(self.root, "website")})
        self.assertEqual(status, 200, payload)
        self.assertEqual(payload["cwd"], os.path.join(self.root, "website"))
        self.assertEqual(payload["previous"], self.root)
        self.assertTrue(payload["changed"])
        self.assertTrue(payload["saved"], "it is written down, not just held")
        status, policy = self.request("GET", "/policy")
        self.assertEqual(policy["cwd"], os.path.join(self.root, "website"),
                         "the bridge now reports the new directory")

    def test_commands_run_in_the_chosen_directory(self):
        self.request("POST", "/config/workspace",
                     {"cwd": os.path.join(self.root, "plugin")})
        result = self.wait_for(self.run_command("pwd"))
        self.assertIn(os.path.join(self.root, "plugin"), result["stdout"],
                      "the AI's own commands follow the reader's choice")

    def test_the_choice_survives_a_restart(self):
        self.request("POST", "/config/workspace",
                     {"cwd": os.path.join(self.root, "notes")})
        fresh = config_for(self.root)
        bridge.load_state(fresh)
        self.assertEqual(fresh["cwd"], os.path.join(self.root, "notes"))

    def test_a_policy_that_stops_allowing_the_folder_takes_it_back(self):
        self.request("POST", "/config/workspace",
                     {"cwd": os.path.join(self.root, "notes")})
        # The operator narrows the policy: only ./website is allowed now.
        narrowed = config_for(os.path.join(self.root, "website"),
                              allowed_dirs=[os.path.join(self.root, "website")],
                              state_file=os.path.join(self.root, "state.json"))
        bridge.load_state(narrowed)
        self.assertEqual(narrowed["cwd"], os.path.join(self.root, "website"),
                         "what the operator allows wins over what the reader picked")

    def test_a_deny_rule_can_keep_a_folder_out_of_reach(self):
        self._ctx.__exit__(None, None, None)
        self._ctx = running_bridge(cwd=self.root, allowed_dirs=[self.root],
                                   deny=[r"/notes$"])
        self.port = self._ctx.__enter__()
        status, payload = self.request("POST", "/config/workspace",
                                       {"cwd": os.path.join(self.root, "notes")})
        self.assertEqual(status, 400, payload)
        self.assertIn("deny rule", payload["error"])
        status, payload = self.request("GET", "/dirs")
        self.assertEqual(status, 200, payload)
        self.assertNotIn("notes", [entry["name"] for entry in payload["dirs"]],
                         "a denied directory is not offered either")

    def test_choosing_something_that_is_not_a_directory_is_refused(self):
        status, payload = self.request("POST", "/config/workspace",
                                       {"cwd": os.path.join(self.root, "README.md")})
        self.assertEqual(status, 400)
        self.assertIn("not a directory", payload["error"])

        status, payload = self.request("POST", "/config/workspace",
                                       {"cwd": os.path.join(self.root, "nowhere")})
        self.assertEqual(status, 400)
        self.assertIn("not a directory", payload["error"])

    def test_a_directory_outside_the_policy_cannot_be_chosen(self):
        outside = tempfile.mkdtemp()
        try:
            status, payload = self.request("POST", "/config/workspace", {"cwd": outside})
            self.assertEqual(status, 400)
            self.assertIn("outside the directories", payload["error"])
            status, policy = self.request("GET", "/policy")
            self.assertEqual(policy["cwd"], self.root, "nothing changed")
        finally:
            os.rmdir(outside)

    def test_a_request_without_a_directory_says_what_to_send(self):
        status, payload = self.request("POST", "/config/workspace", {})
        self.assertEqual(status, 400)
        self.assertIn("cwd", payload["error"])

    def test_choosing_a_folder_never_widens_what_the_bridge_may_touch(self):
        self.request("POST", "/config/workspace",
                     {"cwd": os.path.join(self.root, "website")})
        status, policy = self.request("GET", "/policy")
        self.assertEqual(policy["allowed_dirs"], [self.root],
                         "picking a folder inside the limits cannot extend them")



class OpenBridgeTests(HttpMixin, unittest.TestCase):
    """--no-auth mode: no token, which is only for localhost use."""

    def setUp(self):
        self._ctx = running_bridge(auth_required=False)
        self.port = self._ctx.__enter__()

    def tearDown(self):
        self._ctx.__exit__(None, None, None)

    def test_requests_without_a_token_are_served(self):
        status, payload = self.request("GET", "/health", token=None)
        self.assertEqual(status, 200)
        self.assertFalse(payload["auth_required"])
        status, payload = self.request("POST", "/exec", {"command": "echo open"}, token=None)
        self.assertEqual(status, 202)


if __name__ == "__main__":
    unittest.main(verbosity=2)
