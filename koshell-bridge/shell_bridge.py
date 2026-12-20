#!/usr/bin/env python3
"""KOShell bridge: a small, dependency-free HTTP shell server for KOReader.

Run this on the machine whose terminal you want the AI to reach. The KOShell
KOReader plugin sends one command at a time; this process runs it in a real
shell, records what happened, and hands back the exit code, stdout and stderr.

The plugin never waits on a command: POST /exec starts a job and returns its id,
and the plugin polls GET /jobs/<id>. A slow command therefore cannot freeze the
e-reader's UI, and you can kill it from the reader.

The HTTP API, all of it behind the token:

    GET  /health            what this machine is and how it is limited
    GET  /policy            the rules in force (allow/deny, dirs, search backend)
    POST /exec              start a command        -> {job_id}
    GET  /jobs/<id>         poll one job (incremental output with stdout_since)
    GET  /jobs              the remembered jobs
    POST /jobs/<id>/kill    stop a running command
    GET  /history           the audit trail
    GET  /sessions/list     the reader's saved chats kept on this machine
    GET  /sessions/read     one saved chat, as ready-to-show text
    POST /sessions/save     store one finished session's record
    POST /sessions/delete   remove one saved session
    POST /files/list        list a directory
    POST /files/read        read a file (offset/limit)
    POST /files/write       create or change a file
    POST /files/edit        replace an exact string in a file
    POST /files/mkdir       create directories
    POST /files/remove      delete (off unless allow_remove is true)
    POST /files/search      find text in files
    GET  /files/download    stream one file to the e-reader (?path=)
    GET  /project/zip      zip a file or directory (for "send to e-reader")
    POST /search            web search  (searxng, tavily, brave, serper, exa, duckduckgo)
    POST /fetch             read a web page as text

Only the Python standard library is used, like the KOReader print bridge.

    ./shell_bridge.py --host 0.0.0.0 --port 8788 --token-file ~/.koshell-token

Read the plugin's README before exposing this. A shell server is inherently
powerful; the real security boundary is the OS account it runs as and who can
reach the port, not the pattern matching in this file.
"""

from __future__ import annotations

import argparse
import hmac
import ipaddress
import json
import mimetypes
import os
import socket
import stat
import urllib.parse
import platform
import re
import signal
import subprocess
import sys
import tempfile
import threading
import time
import uuid
from datetime import datetime, timezone
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlsplit

import agent_tools
from agent_tools import ToolError

# Contents
#   Defaults        -- fixed limits, ports and timeouts
#   Audit log       -- every decision, in memory and optionally on disk
#   Jobs            -- one command, its process and its output files
#   Configuration   -- policy file and command line, token resolution
#   Policy          -- allow/deny rules and the cwd guard
#   Job manager     -- background execution, polling, killing
#   HTTP API        -- /health /policy /exec /jobs /history
#   Server assembly -- build_server(), the LAN address helper
#   Command line    -- argparse and main()

VERSION = agent_tools.VERSION

MAX_REQUEST_BYTES = 2 * 1024 * 1024
# ^ One legitimately large payload exists: a finished session's record
# (POST /sessions/save), whose bounded transcript can reach ~1 MB escaped.
# Everything else stays well under a tenth of that.
DEFAULT_PORT = 8788
DEFAULT_TIMEOUT = 120
DEFAULT_MAX_OUTPUT_BYTES = 64 * 1024
MIN_TIMEOUT = 1
MAX_TIMEOUT = 3600
MAX_CONCURRENT_JOBS = 4
JOB_RETENTION_SECONDS = 1800
MAX_DOWNLOAD_BYTES = agent_tools.MAX_DOWNLOAD_BYTES

# How long a stopped command gets to exit on SIGTERM before SIGKILL.
KILL_GRACE_SECONDS = 3.0


# ---------------------------------------------------------------------------
# Audit log
# ---------------------------------------------------------------------------

class AuditLog:
    """Append-only JSONL record of every decision, plus a small memory tail.

    Written even when a command was denied, so the reader can answer "what did
    the AI try to run?" after the fact.
    """

    MEMORY_TAIL = 500

    def __init__(self, path=""):
        self.path = path or ""
        self._lock = threading.Lock()
        self._memory = []

    def record(self, entry: dict) -> dict:
        entry = dict(entry)
        entry.setdefault("time", datetime.now(timezone.utc).isoformat(timespec="seconds"))
        with self._lock:
            self._memory.append(entry)
            if len(self._memory) > self.MEMORY_TAIL:
                del self._memory[: len(self._memory) - self.MEMORY_TAIL]
            if self.path:
                try:
                    target = Path(self.path).expanduser()
                    target.parent.mkdir(parents=True, exist_ok=True)
                    with target.open("a", encoding="utf-8") as handle:
                        handle.write(json.dumps(entry, ensure_ascii=False) + "\n")
                except OSError as exc:
                    print("KOShell bridge: cannot write the audit log: " + str(exc),
                          file=sys.stderr)
        return entry

    def tail(self, limit: int = 50) -> list:
        try:
            limit = max(1, min(500, int(limit)))
        except (TypeError, ValueError):
            limit = 50
        with self._lock:
            return list(self._memory[-limit:])


# ---------------------------------------------------------------------------
# Sessions: the reader's saved chats, stored here on the machine
# ---------------------------------------------------------------------------

SESSIONS_LIMIT = 0  # Records persist until explicitly deleted.
SESSION_ENTRY_CHARS = 3000
SESSION_ANSWER_CHARS = 8000
SESSION_TEXT_CHARS = 100000
SESSION_LINE_CHARS = 600
SESSION_ID_RE = re.compile(r"^[A-Za-z0-9._-]{1,80}$")


class SessionStore:
    """The records of finished sessions, kept here so the e-reader does not.

    The reader sends a bounded transcript once; this machine keeps the JSON
    and renders the display text on request. Opening a saved chat is then one
    bounded string over the wire — never a transcript decoded on the reader,
    which is what crashed KOReader on "entering a chat in the history".

    Everything here is behind the bridge's token like every other endpoint,
    and every save and delete is audited.
    """

    def __init__(self, root: Path):
        self.root = root
        self._lock = threading.Lock()
        try:
            self.root.mkdir(parents=True, exist_ok=True)
        except OSError:
            pass

    def _path(self, session_id: str) -> Path:
        return self.root / (str(session_id) + ".json")

    @staticmethod
    def render(record: dict) -> str:
        """The transcript as readable text, keeping the newest part when the
        whole thing does not fit: the same shape the plugin's own renderer
        produces, so a chat reads the same wherever it was rendered."""
        title = str(record.get("title") or "Session")
        started = str(record.get("started") or "")
        machine = str(record.get("machine") or "")
        head = "\n".join([title, started + ((" on " + machine) if machine else "")])

        kept = []
        budget = 0
        for entry in reversed(record.get("transcript") or []):
            if not isinstance(entry, dict):
                continue
            text = str(entry.get("text") or "")
            if len(text) > SESSION_LINE_CHARS:
                text = text[:SESSION_LINE_CHARS] + "... [cut for display]"
            kind = str(entry.get("kind") or "")
            if kind == "user":
                piece = "YOU\n" + text
            elif kind == "assistant":
                piece = "KOSHELL\n" + text
            elif kind == "thinking":
                piece = "-- thinking --\n" + text
            elif kind == "tool":
                piece = "> " + text
            elif kind == "error":
                piece = "! " + text
            else:
                piece = text
            piece += "\n"
            if budget + len(piece) > SESSION_TEXT_CHARS:
                kept.append("[... showing the newest part; "
                            "older lines cut for display ...]\n")
                break
            kept.append(piece)
            budget += len(piece)
        return head + "\n\n" + "\n".join(reversed(kept))

    def save(self, payload: dict) -> tuple:
        """Store one record. Returns (record, error_message)."""
        if not isinstance(payload, dict):
            return None, "the session must be a JSON object"
        session_id = str(payload.get("id") or "").strip() \
            or (datetime.now().strftime("%Y%m%d-%H%M%S-") + uuid.uuid4().hex)
        if not SESSION_ID_RE.fullmatch(session_id):
            return None, ("a session id may only contain letters, digits, dot, "
                          "dash and underscore")
        transcript = []
        for entry in payload.get("transcript") or []:
            if isinstance(entry, dict):
                text = str(entry.get("text") or "")[:SESSION_ENTRY_CHARS]
                transcript.append({"kind": str(entry.get("kind") or "note"),
                                   "text": text})
        usage = payload.get("usage")
        record = {
            "id": session_id,
            "title": str(payload.get("title") or session_id)[:200],
            "started": str(payload.get("started") or ""),
            "machine": str(payload.get("machine") or ""),
            "answer": str(payload.get("answer") or "")[:SESSION_ANSWER_CHARS],
            "state": str(payload.get("state") or ""),
            "usage": usage if isinstance(usage, dict) else {},
            "transcript": transcript,
        }
        with self._lock:
            try:
                self.root.mkdir(parents=True, exist_ok=True)
                if (self.root / ".deleted" / (session_id + ".json")).exists():
                    return None, "this chat was deleted"
                tmp = self.root / (session_id + ".json.tmp")
                tmp.write_text(json.dumps(record, ensure_ascii=False),
                               encoding="utf-8")
                os.replace(tmp, self._path(session_id))
            except OSError as exc:
                return None, "the session could not be written: " + str(exc)
        return record, None

    def list(self) -> list:
        """Metadata only, newest first — never the transcripts themselves."""
        records = []
        try:
            names = sorted((p.name for p in self.root.glob("*.json")),
                           reverse=True)
        except OSError:
            return records
        for name in names:
            try:
                record = json.loads((self.root / name).read_text(encoding="utf-8"))
            except (OSError, json.JSONDecodeError, UnicodeDecodeError):
                continue
            if not isinstance(record, dict):
                continue
            fallback_id = name[:-5]
            records.append({
                "id": str(record.get("id") or fallback_id),
                "title": str(record.get("title") or fallback_id)[:200],
                "started": str(record.get("started") or ""),
                "machine": str(record.get("machine") or ""),
                "state": str(record.get("state") or ""),
            })
        return records

    def read(self, session_id: str, max_chars: int) -> tuple:
        """One record as ready-to-show text. Returns (body, error_message)."""
        try:
            record = json.loads(self._path(session_id).read_text(encoding="utf-8"))
        except FileNotFoundError:
            return None, "there is no saved session with that id"
        except (OSError, json.JSONDecodeError, UnicodeDecodeError) as exc:
            return None, "that saved session could not be read: " + str(exc)
        if not isinstance(record, dict):
            return None, "that saved session could not be read"
        try:
            cap = max(1000, min(int(max_chars), SESSION_TEXT_CHARS))
        except (TypeError, ValueError):
            cap = SESSION_TEXT_CHARS
        text = SessionStore.render(record)
        if len(text) > cap:
            text = text[len(text) - cap:]  # the newest end is the part to keep
        return {
            "id": str(record.get("id") or session_id),
            "title": str(record.get("title") or session_id)[:200],
            "started": str(record.get("started") or ""),
            "text": text,
        }, None

    def delete(self, session_id: str) -> bool:
        removed = False
        with self._lock:
            # Late mirrors from a disconnected reader must not recreate a deleted chat.
            markers = self.root / ".deleted"
            markers.mkdir(parents=True, exist_ok=True)
            (markers / (session_id + ".json")).touch(mode=0o600)
            for suffix in (".json", ".txt"):
                try:
                    (self.root / (session_id + suffix)).unlink()
                    removed = True
                except FileNotFoundError:
                    pass
        return removed


# ---------------------------------------------------------------------------
# Jobs
# ---------------------------------------------------------------------------

class Job:
    """One command, its process, and the files holding its output."""

    def __init__(self, job_id, command, purpose, cwd, timeout, cfg):
        self.id = job_id
        self.command = command
        self.purpose = purpose or ""
        self.cwd = cwd
        self.timeout = timeout
        self.max_output_bytes = cfg["max_output_bytes"]
        self.status = "queued"
        self.exit_code = None
        self.signal_name = None
        self.error = ""
        self.created_at = time.time()
        self.started_at = None
        self.finished_at = None
        self.killed_by_user = False
        self.stop_requested = False
        self.output_dir = Path(tempfile.mkdtemp(prefix="koshell-job-"))
        self.stdout_path = self.output_dir / "stdout"
        self.stderr_path = self.output_dir / "stderr"
        self.stdout_path.touch()
        self.stderr_path.touch()
        self.process = None
        self.lock = threading.Lock()

    @property
    def duration(self):
        if self.started_at is None:
            return 0.0
        end = self.finished_at if self.finished_at is not None else time.time()
        return round(end - self.started_at, 3)

    def summary(self) -> dict:
        return {
            "id": self.id,
            "command": self.command,
            "purpose": self.purpose,
            "cwd": self.cwd,
            "status": self.status,
            "exit_code": self.exit_code,
            "signal": self.signal_name,
            "duration": self.duration,
            "timeout": self.timeout,
            "created_at": self.created_at,
            "started_at": self.started_at,
            "finished_at": self.finished_at,
            "error": self.error,
        }


# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------

def default_config() -> dict:
    """Defaults, before the config file and the command line are applied."""
    home = os.path.expanduser("~")
    return {
        "mode": "denylist",
        "cwd": home,
        "allowed_dirs": [home],
        "shell": "/bin/bash",
        # A non-login, non-interactive shell sources nothing, so a command's
        # output is only its own (a login shell prints /etc/profile's banner and
        # motd into every result). Add "-l" here if you want login semantics.
        "shell_args": ["-c"],
        "timeout": DEFAULT_TIMEOUT,
        "max_output_bytes": DEFAULT_MAX_OUTPUT_BYTES,
        "max_concurrent_jobs": MAX_CONCURRENT_JOBS,
        "job_retention_seconds": JOB_RETENTION_SECONDS,
        "allow_sudo": False,
        "allow_network": True,
        "allow": list(DEFAULT_ALLOW_PATTERNS),
        "deny": [],
        "env": {},
        "audit_log": "",
        "token": "",
        "token_file": "",
        "description": "",
        # Where settings changed from the reader (the search backend, mainly)
        # are kept so they survive a restart.
        "state_file": "",
        # The deliberate opt-in for "unrestricted" mode, for an operator who
        # cannot put a flag on the bridge's command line (a packaged service,
        # for instance). Writing it into the policy file is the same act as
        # passing --allow-unrestricted: it drops the built-in guard-rails as
        # well as the allow/deny rules, so it is only ever set by hand.
        "allow_unrestricted": False,
        # Where the reader's saved sessions are kept on this machine (see
        # SessionStore): the durable copies of finished chats, rendered on
        # request so the e-reader never decodes a transcript.
        "sessions_dir": "",
        # Files: the agent's hands. Writes are on (the reader confirms each one);
        # deletions are off, so removing a file has to be a deliberate choice.
        "allow_writes": True,
        "allow_remove": False,
        "max_read_bytes": agent_tools.MAX_READ_BYTES,
        # One file sent to the e-reader by /files/download may be this large.
        "max_download_bytes": agent_tools.MAX_DOWNLOAD_BYTES,
        # Web: search backend and page reading.
        "allow_fetch": True,
        "fetch_allow_private": False,
        "fetch_max_bytes": agent_tools.MAX_FETCH_BYTES,
        "fetch_timeout": agent_tools.FETCH_TIMEOUT,
        "search": {
            "provider": "none",
            "searxng_url": "",
            "api_key": "",
            "keys": {},
            "tavily_url": "",
            "brave_url": "",
            "serper_url": "",
            "exa_url": "",
            "duckduckgo_url": "",
            "firecrawl_url": "",
            "max_results": 8,
            "timeout": 20,
            "safe_search": 1,
            "language": "en",
        },
    }


def load_config(path=None) -> dict:
    """Return the default config with the JSON file at *path* layered on top."""
    cfg = default_config()
    if not path:
        load_state(cfg)
        return cfg
    try:
        with open(path, "r", encoding="utf-8") as handle:
            loaded = json.load(handle)
    except FileNotFoundError:
        raise SystemExit("KOShell bridge: config file not found: " + str(path))
    except (OSError, json.JSONDecodeError) as exc:
        raise SystemExit("KOShell bridge: config file is not readable JSON: " + str(exc))

    if not isinstance(loaded, dict):
        raise SystemExit("KOShell bridge: the config file must contain a JSON object")

    known = set(cfg)
    for key, value in loaded.items():
        if key.startswith("_"):
            continue  # keys starting with an underscore document the file
        if key not in known:
            print("KOShell bridge: ignoring unknown config key: " + key, file=sys.stderr)
            continue
        if key in ("allow", "deny", "allowed_dirs", "shell_args") and isinstance(value, list):
            cfg[key] = [str(item) for item in value]
        elif key == "env" and isinstance(value, dict):
            cfg[key] = {str(k): str(v) for k, v in value.items()}
        elif key == "search":
            if not isinstance(value, dict):
                raise SystemExit("KOShell bridge: search must contain a JSON object")
            for name, setting in value.items():
                if name in cfg["search"]:
                    cfg["search"][name] = setting
                else:
                    print("KOShell bridge: ignoring unknown search key: " + name, file=sys.stderr)
        else:
            cfg[key] = value

    if cfg["mode"] not in MODES:
        raise SystemExit(
            "KOShell bridge: mode must be one of " + ", ".join(MODES)
            + " (got " + repr(cfg["mode"]) + ")"
        )
    if str(cfg["search"].get("provider", "none")).lower() not in agent_tools.SEARCH_PROVIDERS:
        raise SystemExit(
            "KOShell bridge: search.provider must be one of "
            + ", ".join(agent_tools.SEARCH_PROVIDERS)
            + " (got " + repr(cfg["search"].get("provider")) + ")"
        )
    # Flags must be real JSON booleans. bool("false") is True, so a quoted
    # "false" in the policy would otherwise switch sudo, unrestricted mode
    # or private fetching ON -- the opposite of what the operator wrote.
    for flag in ("allow_sudo", "allow_network", "allow_unrestricted",
                 "allow_writes", "allow_remove", "allow_fetch",
                 "fetch_allow_private"):
        if not isinstance(cfg.get(flag), bool):
            raise SystemExit(
                "KOShell bridge: " + flag + " must be true or false "
                + "(got " + repr(cfg.get(flag)) + ")")
    for key in ("allow", "deny", "allowed_dirs", "shell_args"):
        if not isinstance(cfg.get(key), list) or not all(
                isinstance(item, str) for item in cfg[key]):
            raise SystemExit(
                "KOShell bridge: " + key + " must be a list of strings "
                + "(got " + repr(cfg.get(key)) + ")")
    if not isinstance(cfg.get("env"), dict):
        raise SystemExit("KOShell bridge: env must contain a JSON object")
    # A pattern that does not compile must fail here, at startup with its
    # name attached, not mid-request inside decide().
    for key in ("allow", "deny"):
        for pattern in cfg[key]:
            try:
                re.compile(pattern)
            except re.error as exc:
                raise SystemExit(
                    "KOShell bridge: " + key + " pattern " + repr(pattern)
                    + " is not a valid regular expression: " + str(exc))
    for number, floor, ceiling, fallback in (
            ("max_concurrent_jobs", 1, 64, MAX_CONCURRENT_JOBS),
            ("job_retention_seconds", 60, 86400, JOB_RETENTION_SECONDS)):
        try:
            cfg[number] = max(floor, min(ceiling, int(cfg[number])))
        except (TypeError, ValueError):
            cfg[number] = fallback
    for number, floor, ceiling in (("max_read_bytes", 1024, agent_tools.MAX_READ_BYTES),
                                   ("fetch_max_bytes", 1024, 16 * 1024 * 1024),
                                   ("max_download_bytes", 1024,
                                    agent_tools.DOWNLOAD_CEILING_BYTES),
                                   ("fetch_timeout", 3, 120)):
        try:
            cfg[number] = max(floor, min(ceiling, int(cfg.get(number) or floor)))
        except (TypeError, ValueError):
            cfg[number] = floor
    cfg["cwd"] = os.path.realpath(os.path.expanduser(str(cfg["cwd"])))
    cfg["allowed_dirs"] = [
        os.path.realpath(os.path.expanduser(str(item))) for item in cfg["allowed_dirs"]
    ] or [cfg["cwd"]]
    if cfg["cwd"] not in cfg["allowed_dirs"]:
        cfg["allowed_dirs"].append(cfg["cwd"])
    cfg["timeout"] = clamp_timeout(cfg["timeout"], cfg)
    try:
        cfg["max_output_bytes"] = max(1024, int(cfg["max_output_bytes"]))
    except (TypeError, ValueError):
        cfg["max_output_bytes"] = DEFAULT_MAX_OUTPUT_BYTES
    load_state(cfg)
    return cfg


def state_file_path(cfg: dict) -> Path:
    """Where reader-set settings are kept: the policy file's state_file, then the
    KOSHELL_STATE_FILE environment variable, then a default under the user's
    state directory. Tests point it somewhere temporary."""
    given = cfg.get("state_file") or os.environ.get("KOSHELL_STATE_FILE") \
        or "~/.local/state/koshell-bridge/state.json"
    return Path(given).expanduser()


def sessions_dir_path(cfg: dict) -> Path:
    """Where the reader's saved sessions live on this machine: the policy
    file's sessions_dir, then the KOSHELL_SESSIONS_DIR environment variable,
    then the default beside the state file. Tests point it somewhere
    temporary."""
    given = cfg.get("sessions_dir") or os.environ.get("KOSHELL_SESSIONS_DIR") \
        or "~/.local/state/koshell-bridge/sessions"
    return Path(given).expanduser()


def save_state(cfg: dict) -> tuple:
    """Write the reader-set settings down, so they survive a restart.

    Only two things are stored this way, and only at the reader's own request:
    the search backend and the working directory. The policy file stays the
    operator's, and on the next start it still has the final say about which
    directories are allowed. The file is written 0600 because it can hold a
    search API key."""
    path = state_file_path(cfg)
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        existing = {}
        if path.exists():
            try:
                loaded = json.loads(path.read_text(encoding="utf-8"))
                if isinstance(loaded, dict):
                    existing = loaded
            except (OSError, ValueError):
                existing = {}
        existing["search"] = cfg.get("search") or {}
        existing["cwd"] = cfg.get("cwd") or ""
        with tempfile.NamedTemporaryFile(dir=path.parent, mode="w", encoding="utf-8",
                                         delete=False) as handle:
            temporary_path = Path(handle.name)
            try:
                json.dump(existing, handle, indent=2, ensure_ascii=False)
                handle.flush()
                os.replace(temporary_path, path)
            finally:
                temporary_path.unlink(missing_ok=True)
    except OSError as exc:
        return False, str(exc)
    return True, None


def load_state(cfg: dict) -> None:
    """Layer reader-set settings over the policy file, at startup.

    The working directory is put back through resolve_path, so a policy file
    that has since removed a root, or added a deny rule, revokes the choice:
    what the operator allows always wins over what the reader once picked.
    """
    path = state_file_path(cfg)
    try:
        state = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return
    if not isinstance(state, dict):
        return
    search = state.get("search")
    if isinstance(search, dict):
        known = default_config()["search"]
        cfg.setdefault("search", {})
        for name, value in search.items():
            if name in known:
                cfg["search"][name] = value

    chosen = state.get("cwd")
    if isinstance(chosen, str) and chosen.strip():
        try:
            candidate = agent_tools.resolve_path(chosen, cfg)
        except agent_tools.ToolError:
            candidate = ""
        if candidate and os.path.isdir(candidate):
            cfg["cwd"] = candidate


def build_env(cfg: dict) -> dict:
    """A small, predictable environment for the shell.

    The bridge's own environment is not inherited: a plugin command should not
    depend on (or be able to read) whatever the service happened to be started
    with. Add anything a command needs under "env" in the policy file.
    """
    env = {
        "PATH": "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
        "HOME": cfg["cwd"],
        "LANG": "C.UTF-8",
        "LC_ALL": "C.UTF-8",
        "TERM": "dumb",
        "KOSHELL_BRIDGE": VERSION,
        "SHELL": cfg["shell"],
    }
    env.update(cfg.get("env") or {})
    return env


def resolve_token(cfg: dict, cli_token=None, cli_token_file=None) -> str:
    """Command line beats environment beats the policy file."""
    if cli_token:
        return cli_token
    if cli_token_file:
        return read_token_file(cli_token_file)
    if os.environ.get("KOSHELL_TOKEN"):
        return os.environ["KOSHELL_TOKEN"].strip()
    if cfg.get("token"):
        return str(cfg["token"]).strip()
    if cfg.get("token_file"):
        return read_token_file(cfg["token_file"])
    return ""


def read_token_file(path) -> str:
    try:
        token = Path(path).expanduser().read_text(encoding="utf-8").strip()
    except OSError as exc:
        raise SystemExit("KOShell bridge: cannot read the token file " + str(path) + ": " + str(exc))
    if not token:
        raise SystemExit("KOShell bridge: the token file " + str(path) + " is empty")
    return token


# ---------------------------------------------------------------------------
# Policy
# ---------------------------------------------------------------------------

# Commands refused in every mode except "unrestricted". These are guard-rails
# against a plausible-looking mistake, not a security sandbox: a shell can
# express the same thing a dozen ways. The trustworthy boundary is the user
# account this process runs as (and where the port is reachable from).
HARD_DENY_PATTERNS = [
    (r"\brm\s+-\S*[rf]\S*\s+(/|/\*|~|\$HOME)(\s|$)", "recursive delete of / or your home directory"),
    (r"\brm\s+-\S*[rf]\S*\s+/(etc|usr|bin|sbin|boot|var|lib|lib64|opt)(\s|/|$)", "delete of a system directory"),
    (r"\bmkfs(\.\w+)?\b", "creating a filesystem"),
    (r"\bdd\b[^\n]*\bof=/dev/", "raw write to a block device"),
    (r">\s*/dev/(sd|nvme|mmcblk|disk|vd)", "raw write to a block device"),
    (r"\b(shutdown|reboot|poweroff|halt)\b", "changing power state"),
    (r":\s*\(\s*\)\s*\{.*\}\s*;?\s*:", "fork bomb"),
    (r"\bchmod\s+(-\S+\s+)*777\s+/(\s|$)", "chmod 777 on the filesystem root"),
    (r"\bchown\s+(-\S+\s+)*\S+\s+/(\s|$)", "chown on the filesystem root"),
    (r">\s*/etc/(passwd|shadow|sudoers|fstab)", "overwriting a system authentication file"),
    (r"\b(userdel|groupdel|deluser)\b", "deleting a user or group"),
    (r"\bhistory\s+-c\b", "clearing shell history"),
    (r"\brm\s+[^\n]*\.bash_history", "deleting shell history"),
]

# Refused unless allow_sudo is true.
SUDO_PATTERNS = [
    r"(^|[;&|]\s*)(sudo|su|doas|pkexec)\b",
]

# Refused unless allow_network is true (default true: fetching a page or
# checking a service is a normal thing to ask for).
NETWORK_PATTERNS = [
    r"\b(curl|wget|nc|netcat|ncat|ssh|scp|sftp|rsync|telnet|socat)\b",
    r"/dev/(tcp|udp)/",
]

# Starting points for "strict" mode, where only these run. Operators are meant
# to edit this list; it is deliberately readable rather than clever.
DEFAULT_ALLOW_PATTERNS = [
    r"^\s*(ls|pwd|whoami|id|date|uptime|hostname|uname|echo)\b",
    r"^\s*(df|free|du|lsblk|mount)\b",
    r"^\s*(cat|head|tail|less|wc|stat|file|readlink|realpath)\b",
    r"^\s*(grep|egrep|fgrep|rg|find|locate|sort|uniq|cut|tr|awk|sed)\b",
    r"^\s*(ps|top|htop|pgrep|systemctl\s+status|journalctl)\b",
    r"^\s*(git\s+(status|log|diff|show|branch|remote))\b",
    r"^\s*(nproc|lscpu|lsusb|lspci|ip\s+(addr|route|link)|ifconfig)\b",
    r"^\s*(ping|dig|host|nslookup|traceroute)\b",
    r"^\s*(python3?\s+-m\s+json.tool|jq)\b",
]

MODES = ("strict", "denylist", "unrestricted")


def normalize_for_matching(command: str) -> str:
    """Collapse whitespace so a pattern is not defeated by extra spaces.

    Purely cosmetic: this does not parse the shell, it only stops
    "rm    -rf  /" from looking different to a pattern than "rm -rf /".
    """
    return re.sub(r"[ \t]+", " ", command).strip()


def decide(command, cfg: dict) -> tuple:
    """Return (allowed, reason). The reason is shown to the model and the user."""
    if not isinstance(command, str) or not command.strip():
        return False, "the command is empty"
    if "\x00" in command:
        return False, "the command contains a NUL byte"

    normalized = normalize_for_matching(command)
    mode = cfg["mode"]

    if mode == "unrestricted":
        return True, "allowed: the bridge is in unrestricted mode"

    for pattern, why in HARD_DENY_PATTERNS:
        if re.search(pattern, normalized, re.IGNORECASE):
            return False, "the bridge refuses this: " + why

    if not cfg["allow_sudo"]:
        for pattern in SUDO_PATTERNS:
            if re.search(pattern, normalized, re.IGNORECASE):
                return False, "the bridge refuses privilege escalation: allow_sudo is off"

    if not cfg["allow_network"]:
        for pattern in NETWORK_PATTERNS:
            if re.search(pattern, normalized, re.IGNORECASE):
                return False, "the bridge refuses network commands: allow_network is off"

    for pattern in cfg["deny"]:
        if re.search(pattern, normalized):
            return False, "the command matches a deny rule: " + pattern

    if mode == "strict":
        for pattern in cfg["allow"]:
            if re.search(pattern, normalized):
                return True, "allowed by the allow rule: " + pattern
        return False, "strict mode: the command matches no allow rule"

    return True, "allowed: the command matches no deny rule"


def resolve_cwd(requested, cfg: dict) -> tuple:
    """Return (cwd, error). A requested directory must sit under an allowed one."""
    base = cfg["cwd"]
    if requested is None or requested == "":
        return base, None
    if not isinstance(requested, str) or "\x00" in requested:
        return None, "the working directory must be a valid path"
    try:
        candidate = os.path.realpath(os.path.join(base, os.path.expanduser(requested)))
    except (OSError, ValueError) as exc:
        return None, "the working directory is not usable: " + str(exc)
    for allowed in cfg["allowed_dirs"]:
        if agent_tools.is_inside(candidate, allowed):
            if os.path.isdir(candidate):
                return candidate, None
            return None, "the working directory does not exist: " + candidate
    return None, (
        "the working directory " + candidate + " is outside the directories this "
        "bridge may work in (" + ", ".join(cfg["allowed_dirs"]) + ")"
    )




# ---------------------------------------------------------------------------
# Job manager
# ---------------------------------------------------------------------------

class JobManager:
    """Runs commands in the background and remembers their output on disk.

    Output goes to files rather than pipes so a finished job's output can be
    read (and re-read incrementally) after the process is gone, and so a chatty
    command cannot block on a full pipe.
    """

    def __init__(self, cfg: dict, audit: AuditLog):
        self.cfg = cfg
        self.audit = audit
        self.started_at = time.time()
        self._lock = threading.Lock()
        self._jobs = {}
        self._order = []

    def active_count(self) -> int:
        with self._lock:
            return sum(1 for job in self._jobs.values() if job.status in ("queued", "running"))

    def create(self, command: str, purpose: str, cwd: str, timeout: int) -> Job:
        job = Job(uuid.uuid4().hex[:16], command, purpose, cwd, timeout, self.cfg)
        with self._lock:
            active = sum(1 for other in self._jobs.values()
                         if other.status in ("queued", "running"))
            if active >= int(self.cfg["max_concurrent_jobs"]):
                self._remove_output(job)
                raise ToolError(
                    "the bridge is already running " + str(active)
                    + " commands (its max_concurrent_jobs limit); "
                    + "wait for one to finish and try again")
            self._jobs[job.id] = job
            self._order.append(job.id)
        self.gc()
        return job

    def start(self, job: Job) -> None:
        thread = threading.Thread(target=self._run, args=(job,), name="koshell-" + job.id,
                                  daemon=True)
        thread.start()

    def get(self, job_id: str):
        with self._lock:
            return self._jobs.get(job_id)

    def list(self, limit: int = 20) -> list:
        try:
            limit = max(1, min(200, int(limit)))
        except (TypeError, ValueError):
            limit = 20
        with self._lock:
            ids = list(self._order[-limit:])
            return [self._jobs[job_id].summary() for job_id in reversed(ids)
                    if job_id in self._jobs]

    def gc(self) -> None:
        """Forget finished jobs whose retention window has passed."""
        cutoff = time.time() - self.cfg["job_retention_seconds"]
        with self._lock:
            stale = [
                job_id for job_id in self._order
                if job_id in self._jobs
                and self._jobs[job_id].finished_at is not None
                and self._jobs[job_id].finished_at < cutoff
            ]
            for job_id in stale:
                job = self._jobs.pop(job_id, None)
                if job is not None:
                    self._remove_output(job)
            if stale:
                self._order = [job_id for job_id in self._order if job_id in self._jobs]

    @staticmethod
    def _remove_output(job: Job) -> None:
        for path in (job.stdout_path, job.stderr_path):
            try:
                path.unlink()
            except OSError:
                pass
        try:
            job.output_dir.rmdir()
        except OSError:
            pass

    # -- execution --------------------------------------------------------
    def _run(self, job: Job) -> None:
        cfg = self.cfg
        try:
            with job.stdout_path.open("wb") as out, job.stderr_path.open("wb") as err:
                try:
                    process = subprocess.Popen(
                        [cfg["shell"]] + list(cfg["shell_args"]) + [job.command],
                        cwd=job.cwd,
                        env=build_env(cfg),
                        stdin=subprocess.DEVNULL,
                        stdout=out,
                        stderr=err,
                        start_new_session=True,
                    )
                except OSError as exc:
                    with job.lock:
                        job.status = "failed"
                        job.error = "the shell could not be started: " + str(exc)
                    self._finish(job)
                    return
                # Publish the process and take the status in one step: a stop
                # requested while the shell was still starting must not be
                # overwritten by "running" (it would leave the command with no
                # way to be stopped and no id the reader could kill).
                with job.lock:
                    job.process = process
                    job.started_at = time.time()
                    stop_now = job.stop_requested
                    if not stop_now:
                        job.status = "running"
                if stop_now:
                    self.terminate(job)
                    self._finish(job)
                    return
                try:
                    code = job.process.wait(timeout=job.timeout)
                except subprocess.TimeoutExpired:
                    self.terminate(job)
                    with job.lock:
                        job.status = "timeout"
                        job.error = (
                            "the command exceeded its " + str(job.timeout)
                            + " second timeout and was stopped"
                        )
                    self._finish(job)
                    return
                with job.lock:
                    job.exit_code = code
                    if job.status != "killed":
                        job.status = "completed" if code == 0 else "failed"
        except OSError as exc:
            with job.lock:
                job.status = "failed"
                job.error = "writing the command output failed: " + str(exc)
        self._finish(job)

    def _finish(self, job: Job) -> None:
        with job.lock:
            job.finished_at = time.time()
            if job.exit_code is None and job.process is not None:
                job.exit_code = job.process.returncode
            summary = job.summary()
        self.audit.record({
            "event": "exec_finished",
            "job_id": job.id,
            "command": job.command,
            "status": summary["status"],
            "exit_code": summary["exit_code"],
            "duration": summary["duration"],
        })

    def terminate(self, job: Job) -> None:
        """SIGTERM the process group, then SIGKILL it if it will not go.

        Safe to call before the shell has started: the stop flag is what makes
        the kill stick, and _run terminates the process as soon as it exists.
        """
        with job.lock:
            process = job.process
        if process is None or process.poll() is not None:
            return
        try:
            os.killpg(os.getpgid(process.pid), signal.SIGTERM)
        except OSError:
            try:
                process.terminate()
            except OSError:
                return
        try:
            process.wait(timeout=KILL_GRACE_SECONDS)
        except subprocess.TimeoutExpired:
            try:
                os.killpg(os.getpgid(process.pid), signal.SIGKILL)
            except OSError:
                try:
                    process.kill()
                except OSError:
                    pass
            try:
                process.wait(timeout=KILL_GRACE_SECONDS)
            except subprocess.TimeoutExpired:
                pass

    def kill(self, job_id: str, by: str = "the reader") -> tuple:
        job = self.get(job_id)
        if job is None:
            return False, "there is no job with that id"
        with job.lock:
            if job.status not in ("queued", "running"):
                return False, "that command already finished (" + job.status + ")"
            job.status = "killed"
            job.killed_by_user = True
            job.stop_requested = True
            job.error = "stopped on request from " + by
        self.terminate(job)
        self.audit.record({"event": "kill", "job_id": job.id, "command": job.command, "by": by})
        return True, "the command was stopped"

    # -- output -----------------------------------------------------------
    def read_output(self, job: Job, stream: str = "stdout", since: int = 0, cap=None) -> tuple:
        """Return (text, next_offset, truncated) for one stream.

        *since* is a byte offset, so the reader can ask for only what is new
        since its last poll; *cap* bounds how much a single call hands over.
        A truncated read says so in the text itself, so neither the model nor
        the reader can mistake a cut page of output for the whole thing.
        """
        try:
            cap = self.cfg["max_output_bytes"] if cap is None else max(1, int(cap))
            since = max(0, int(since))
        except (TypeError, ValueError):
            cap, since = self.cfg["max_output_bytes"], 0
        path = job.stdout_path if stream == "stdout" else job.stderr_path
        try:
            with path.open("rb") as handle:
                handle.seek(0, os.SEEK_END)
                size = handle.tell()
                if since >= size:
                    return "", size, False
                handle.seek(since)
                raw = handle.read(cap)
        except OSError as exc:
            return "[the bridge could not read this output: " + str(exc) + "]", since, False
        text = raw.decode("utf-8", errors="replace")
        next_offset = since + len(raw)
        truncated = size > next_offset
        if truncated:
            text += "\n[... " + str(size - next_offset) + " more bytes were not shown ...]"
        return text, next_offset, truncated

    def result(self, job: Job, since_stdout: int = 0, since_stderr: int = 0,
               include_output: bool = True) -> dict:
        # Snapshot the job before reading output. A job finishing during the
        # read will report completion and its final output on the next poll.
        with job.lock:
            payload = job.summary()
        stdout, stderr = "", ""
        next_stdout, next_stderr = since_stdout, since_stderr
        cut_out = cut_err = False
        if include_output:
            stdout, next_stdout, cut_out = self.read_output(job, "stdout", since_stdout)
            stderr, next_stderr, cut_err = self.read_output(job, "stderr", since_stderr)
        payload.update({
            "stdout": stdout,
            "stderr": stderr,
            "stdout_next": next_stdout,
            "stderr_next": next_stderr,
            "stdout_truncated": cut_out,
            "stderr_truncated": cut_err,
            "max_output_bytes": job.max_output_bytes,
            "running": payload["status"] in ("queued", "running"),
        })
        return payload


# ---------------------------------------------------------------------------
# HTTP API
# ---------------------------------------------------------------------------

class BridgeHandler(BaseHTTPRequestHandler):
    """The whole wire API. Plain HTTP/1.0 with Content-Length on every reply.

    HTTP/1.0 (the BaseHTTPRequestHandler default) means one connection per
    request, which is what LuaSocket does anyway; it also means a rejected
    request can never desynchronise a kept-alive connection.
    """

    server_version = "KOShellBridge/" + VERSION
    sys_version = ""
    cfg = None
    jobs = None
    audit = None
    sessions = None
    token = ""
    auth_required = True

    # -- plumbing ---------------------------------------------------------
    def log_message(self, fmt, *args):
        print("[koshell-bridge] " + (fmt % args), file=sys.stderr, flush=True)

    def _send_json(self, code, payload):
        body = json.dumps(payload, ensure_ascii=False, default=str).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-KOShell-Bridge", VERSION)
        self.end_headers()
        try:
            self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def _error(self, code, message, **extra):
        payload = {"error": message}
        payload.update(extra)
        self._send_json(code, payload)

    def _authorized(self):
        if not self.auth_required:
            return True
        header = self.headers.get("Authorization") or ""
        presented = ""
        if header.lower().startswith("bearer "):
            presented = header[7:].strip()
        if not presented:
            presented = (self.headers.get("X-KOShell-Token") or "").strip()
        if not presented:
            return False
        return hmac.compare_digest(presented.encode("utf-8"), self.token.encode("utf-8"))

    def _route(self):
        split = urlsplit(self.path)
        query = parse_qs(split.query)
        return split.path.rstrip("/") or "/", query

    def _body(self):
        try:
            length = int(self.headers.get("Content-Length") or 0)
        except ValueError:
            return None, "the Content-Length header is not a number"
        if length <= 0:
            return {}, None
        if length > MAX_REQUEST_BYTES:
            return None, "the request body is larger than this bridge accepts"
        try:
            raw = self.rfile.read(length)
            payload = json.loads(raw.decode("utf-8"))
        except (OSError, UnicodeDecodeError, json.JSONDecodeError) as exc:
            return None, "the request body is not readable JSON: " + str(exc)
        if not isinstance(payload, dict):
            return None, "the request body must be a JSON object"
        return payload, None

    @staticmethod
    def _int_param(query, name, default=0):
        try:
            return int(query.get(name, [default])[0])
        except (TypeError, ValueError):
            return default

    # -- endpoints --------------------------------------------------------
    def do_GET(self):
        if not self._authorized():
            return self._error(HTTPStatus.UNAUTHORIZED,
                               "this bridge needs a token: send Authorization: Bearer <token>")
        path, query = self._route()
        if path in ("/", "/health"):
            return self._health()
        if path == "/policy":
            return self._policy()
        if path == "/jobs":
            return self._send_json(HTTPStatus.OK,
                                   {"jobs": self.jobs.list(self._int_param(query, "limit", 20))})
        if path.startswith("/jobs/"):
            job_id, _, action = path[len("/jobs/"):].partition("/")
            if action == "":
                return self._job_status(job_id, query)
            if action == "kill":
                return self._error(HTTPStatus.METHOD_NOT_ALLOWED,
                                   "send a POST to /jobs/<id>/kill")
            return self._error(HTTPStatus.NOT_FOUND, "no such endpoint: " + path)
        if path == "/history":
            return self._send_json(HTTPStatus.OK,
                                   {"entries": self.audit.tail(self._int_param(query, "limit", 50))})
        # The reader's saved chats, kept here so opening one never decodes a
        # transcript on the e-reader (see SessionStore).
        if path == "/sessions/list":
            records = self.sessions.list()
            term = str(query.get("q", [""])[0]).casefold()
            if term:
                records = [r for r in records if term in (r["title"] + " " + r["started"] + " " + r["machine"]).casefold()]
            offset = max(0, self._int_param(query, "offset", 0))
            limit = max(1, min(100, self._int_param(query, "limit", 50)))
            page = records[offset:offset + limit]
            return self._send_json(HTTPStatus.OK, {"sessions": page, "total": len(records),
                "next_offset": offset + len(page), "has_more": offset + len(page) < len(records)})

        if path == "/sessions/read":
            return self._sessions_read(query)
        # Readable over GET as well, so the same calls can be checked from a
        # terminal with curl before the reader is set up.
        if path == "/search":
            return self._web_search({
                "query": query.get("q", [""])[0],
                "max_results": self._int_param(query, "max_results", None),
                "provider": query.get("provider", [None])[0],
            })
        if path == "/fetch":
            return self._web_fetch({
                "url": query.get("url", [""])[0],
                "max_chars": self._int_param(query, "max_chars", None),
            })
        if path == "/dirs":
            return self._dirs(query.get("path", [None])[0],
                              str(query.get("hidden", ["0"])[0]).lower()
                              in ("1", "true", "yes"))
        if path == "/files/download":
            return self._file_download(query.get("path", [None])[0])
        if path == "/project/zip":
            return self._project_zip(query.get("path", [None])[0])
        return self._error(HTTPStatus.NOT_FOUND, "no such endpoint: " + path)

    def do_POST(self):
        if not self._authorized():
            return self._error(HTTPStatus.UNAUTHORIZED,
                               "this bridge needs a token: send Authorization: Bearer <token>")
        path, _query = self._route()
        payload, error = self._body()
        if error:
            return self._error(HTTPStatus.BAD_REQUEST, error)
        if path == "/exec":
            return self._exec(payload)
        if path == "/files/list":
            return self._files_list(payload)
        if path == "/files/read":
            return self._files_read(payload)
        if path == "/files/write":
            return self._files_write(payload)
        if path in ("/files/edit", "/files/preview-edit"):
            return self._files_edit(payload, preview=path == "/files/preview-edit")
        if path == "/files/undo-edit":
            return self._run_tool("undo_edit", "review or restore a file edit", self.checkpoints.undo_edit, {
                "undo_id": payload.get("undo_id"), "expected_revision": payload.get("expected_revision"),
            })
        if path == "/files/mkdir":
            return self._files_mkdir(payload)
        if path == "/files/remove":
            return self._files_remove(payload)
        if path == "/files/search":
            return self._files_search(payload)
        if path == "/files/download":
            return self._file_download(payload.get("path"))
        if path == "/search":
            return self._web_search(payload)
        if path == "/dirs":
            return self._dirs(payload.get("path"), bool(payload.get("hidden")))
        if path == "/fetch":
            return self._web_fetch(payload)
        if path == "/config/search":
            return self._config_search(payload)
        if path == "/config/workspace":
            return self._config_workspace(payload)
        if path == "/sessions/save":
            return self._sessions_save(payload)
        if path == "/sessions/delete":
            return self._sessions_delete(payload)
        if path == "/sessions/rename":
            session_id = str(payload.get("id") or "")
            title = str(payload.get("title") or "").strip()[:80]
            if not SESSION_ID_RE.fullmatch(session_id) or not title:
                return self._error(HTTPStatus.BAD_REQUEST, "a valid session ID and title are required")
            with self.sessions._lock:
                try:
                    record = json.loads(self.sessions._path(session_id).read_text(encoding="utf-8"))
                    record["title"] = title
                    temp = self.sessions._path(session_id).with_suffix(".json.tmp")
                    temp.write_text(json.dumps(record, ensure_ascii=False), encoding="utf-8")
                    os.replace(temp, self.sessions._path(session_id))
                except (OSError, ValueError, TypeError):
                    return self._error(HTTPStatus.NOT_FOUND, "that chat could not be renamed")
            self.audit.record({"event": "session_rename", "session_id": session_id})
            return self._send_json(HTTPStatus.OK, {"id": session_id, "title": title})
        if path.startswith("/jobs/") and path.endswith("/kill"):
            job_id = path[len("/jobs/"):-len("/kill")].strip("/")
            if self.jobs.get(job_id) is None:
                return self._error(
                    HTTPStatus.NOT_FOUND,
                    "there is no job with that id on this bridge (it may have expired)")
            ok, message = self.jobs.kill(job_id, by="the reader")
            if not ok:
                return self._error(HTTPStatus.CONFLICT, message)
            return self._send_json(HTTPStatus.OK, {"job_id": job_id, "killed": True,
                                                   "message": message})
        return self._error(HTTPStatus.NOT_FOUND, "no such endpoint: " + path)

    # -- payloads ---------------------------------------------------------
    def _health(self):
        """Everything the reader needs to describe this machine honestly."""
        cfg = self.cfg
        try:
            import pwd
            user = pwd.getpwuid(os.getuid()).pw_name
        except (ImportError, KeyError, OSError):
            user = os.environ.get("USER", "")
        self._send_json(HTTPStatus.OK, {
            "server": "KOShell bridge",
            "version": VERSION,
            "edit_review": True,
            "host": platform.node(),
            "user": user,
            "uid": os.getuid() if hasattr(os, "getuid") else -1,
            "platform": platform.platform(),
            "machine": platform.machine(),
            "python": platform.python_version(),
            "cwd": cfg["cwd"],
            "shell": cfg["shell"],
            "mode": cfg["mode"],
            "description": cfg["description"],
            "allow_sudo": cfg["allow_sudo"],
            "allow_network": cfg["allow_network"],
            "timeout": cfg["timeout"],
            "max_output_bytes": cfg["max_output_bytes"],
            "max_download_bytes": cfg["max_download_bytes"],
            "max_concurrent_jobs": cfg["max_concurrent_jobs"],
            "jobs_active": self.jobs.active_count(),
            "jobs_remembered": len(self.jobs.list(200)),
            "auth_required": self.auth_required,
            "audit_log": cfg["audit_log"] or "",
            "started_at": datetime.fromtimestamp(self.jobs.started_at, timezone.utc)
                          .isoformat(timespec="seconds"),
            "uptime_seconds": round(time.time() - self.jobs.started_at, 1),
        })

    def _policy(self):
        cfg = self.cfg
        search = agent_tools.search_config(cfg)
        self._send_json(HTTPStatus.OK, {
            "mode": cfg["mode"],
            "description": cfg["description"],
            "cwd": cfg["cwd"],
            "allowed_dirs": cfg["allowed_dirs"],
            "shell": cfg["shell"],
            "timeout": cfg["timeout"],
            "max_output_bytes": cfg["max_output_bytes"],
            "max_concurrent_jobs": cfg["max_concurrent_jobs"],
            "job_retention_seconds": cfg["job_retention_seconds"],
            "allow_sudo": cfg["allow_sudo"],
            "allow_network": cfg["allow_network"],
            "allow_writes": cfg["allow_writes"],
            "allow_remove": cfg["allow_remove"],
            "allow_fetch": cfg["allow_fetch"],
            "fetch_allow_private": cfg["fetch_allow_private"],
            "fetch_max_bytes": cfg["fetch_max_bytes"],
            "max_read_bytes": cfg["max_read_bytes"],
            "max_download_bytes": cfg["max_download_bytes"],
            "allow": cfg["allow"],
            "deny": cfg["deny"],
            "search": {
                "provider": search["provider"],
                "max_results": search["max_results"],
                "has_key": bool(agent_tools.provider_key(search, search["provider"])),
                "searxng_url": search["searxng_url"],
            },
            "hard_deny": [{"pattern": pattern, "reason": why}
                          for pattern, why in HARD_DENY_PATTERNS],
        })

    def _job_status(self, job_id, query):
        job = self.jobs.get(job_id)
        if job is None:
            return self._error(
                HTTPStatus.NOT_FOUND,
                "there is no job with that id on this bridge (it may have expired)")
        include = str(query.get("output", ["1"])[0]).lower() not in ("0", "false", "no")
        payload = self.jobs.result(
            job,
            self._int_param(query, "stdout_since", 0),
            self._int_param(query, "stderr_since", 0),
            include,
        )
        self._send_json(HTTPStatus.OK, payload)

    def _exec(self, payload):
        cfg = self.cfg
        command = payload.get("command")
        purpose = payload.get("purpose") or ""
        remote = self.client_address[0] if self.client_address else "?"
        entry = {
            "event": "exec_request",
            "command": command,
            "purpose": purpose,
            "cwd": payload.get("cwd") or cfg["cwd"],
            "remote": remote,
        }

        # Commands may run in parallel up to the policy's
        # max_concurrent_jobs, which JobManager.create enforces.

        allowed, reason = decide(command, cfg)
        entry["decision"] = "allowed" if allowed else "denied"
        entry["reason"] = reason
        if not allowed:
            self.audit.record(entry)
            return self._error(HTTPStatus.FORBIDDEN, reason)

        cwd, cwd_error = resolve_cwd(payload.get("cwd"), cfg)
        if cwd_error:
            entry["decision"] = "denied"
            entry["reason"] = cwd_error
            self.audit.record(entry)
            return self._error(HTTPStatus.BAD_REQUEST, cwd_error)

        timeout = clamp_timeout(payload.get("timeout"), cfg)
        try:
            job = self.jobs.create(command, purpose, cwd, timeout)
        except ToolError as exc:
            entry["decision"] = "denied"
            entry["reason"] = str(exc)
            self.audit.record(entry)
            return self._error(HTTPStatus.TOO_MANY_REQUESTS, str(exc))
        entry["job_id"] = job.id
        entry["timeout"] = timeout
        self.audit.record(entry)
        self.jobs.start(job)
        self._send_json(HTTPStatus.ACCEPTED, {
            "job_id": job.id,
            "command": command,
            "cwd": cwd,
            "timeout": timeout,
            "status": "queued",
            "decision": reason,
        })

    # -- files and web ----------------------------------------------------
    def _run_tool(self, event, summary, function, arguments):
        """Call one agent_tools function, audit it, and turn it into a reply.

        Every one of these is audited with what was asked for (a path, a pattern,
        a URL) rather than the whole payload, so the log stays readable and never
        stores an entire file's contents.
        """
        remote = self.client_address[0] if self.client_address else "?"
        try:
            result = function(self.cfg, **arguments)
        except ToolError as exc:
            self.audit.record({"event": event, "decision": "denied", "reason": str(exc),
                               "remote": remote, "request": summary})
            return self._error(HTTPStatus.BAD_REQUEST, str(exc))
        except Exception as exc:  # noqa: BLE001 - never leak a traceback to the reader
            self.audit.record({"event": event, "decision": "failed", "reason": str(exc),
                               "remote": remote, "request": summary})
            return self._error(HTTPStatus.INTERNAL_SERVER_ERROR,
                               "the bridge hit an unexpected error: " + str(exc))
        entry = {"event": event, "decision": "allowed", "remote": remote, "request": summary}
        if isinstance(result, dict):
            entry["result"] = {key: result[key] for key in
                               ("count", "replacements", "bytes_written", "removed",
                                "truncated", "provider", "size_after")
                               if key in result}
        self.audit.record(entry)
        self._send_json(HTTPStatus.OK, result)

    def _files_list(self, payload):
        requested = payload.get("path") or self.cfg["cwd"]
        self._run_tool("files_list", requested, agent_tools.list_directory, {
            "path": requested,
            "recursive": bool(payload.get("recursive")),
            "depth": payload.get("depth", 2),
            "show_hidden": bool(payload.get("show_hidden")),
        })

    def _files_read(self, payload):
        self._run_tool("files_read", payload.get("path"), agent_tools.read_file, {
            "path": payload.get("path"),
            "offset": payload.get("offset", 0),
            "limit": payload.get("limit"),
        })

    def _files_write(self, payload):
        mode = payload.get("mode", "overwrite")
        content = payload.get("content")
        summary = str(payload.get("path")) + " (" + str(mode) + ", " + \
            str(len(content) if isinstance(content, str) else 0) + " chars)"
        self._run_tool("files_write", summary, agent_tools.write_file, {
            "path": payload.get("path"),
            "content": content,
            "mode": mode,
        })

    def _files_edit(self, payload, preview=False):
        find = payload.get("find")
        summary = str(payload.get("path")) + " (" + str(len(find) if isinstance(find, str) else 0) + " chars)"
        self._run_tool("preview_edit" if preview else "files_edit", summary, self.checkpoints.edit, {
            "preview": preview, "expected_revision": payload.get("expected_revision"),
            "path": payload.get("path"),
            "find": find,
            "replace": payload.get("replace"),
            "replace_all": bool(payload.get("replace_all")),
        })

    def _files_mkdir(self, payload):
        self._run_tool("files_mkdir", payload.get("path"), agent_tools.make_directory,
                       {"path": payload.get("path")})

    def _files_remove(self, payload):
        summary = str(payload.get("path")) + (" (recursive)" if payload.get("recursive") else "")
        self._run_tool("files_remove", summary, agent_tools.remove_path, {
            "path": payload.get("path"),
            "recursive": bool(payload.get("recursive")),
        })

    def _files_search(self, payload):
        summary = (str(payload.get("pattern")) + " in " + str(payload.get("path") or self.cfg["cwd"])
                   + (" (regex)" if payload.get("regex") else ""))
        self._run_tool("files_search", summary, agent_tools.search_files, {
            "pattern": payload.get("pattern"),
            "path": payload.get("path"),
            "regex": bool(payload.get("regex")),
            "case_sensitive": bool(payload.get("case_sensitive")),
            "file_glob": payload.get("file_glob"),
            "max_results": payload.get("max_results", 60),
        })

    def _web_search(self, payload):
        # `api_key` is the reader's own key, sent with the request and used for this
        # call only. It is deliberately not part of the audit summary below, so it
        # never reaches the log.
        self._run_tool("web_search", payload.get("query"), agent_tools.web_search, {
            "query": payload.get("query"),
            "max_results": payload.get("max_results"),
            "provider": payload.get("provider"),
            "api_key": payload.get("api_key"),
        })

    def _web_fetch(self, payload):
        self._run_tool("web_fetch", payload.get("url"), agent_tools.fetch_url, {
            "url": payload.get("url"),
            "max_chars": payload.get("max_chars"),
            "max_bytes": payload.get("max_bytes"),
        })

    def _config_search(self, payload):
        """Change the search backend at the reader's request.

        The reader is where the key is *typed*; this machine is where it is
        *kept*. The key never travels back: the answer reports has_key instead of
        the key itself, exactly like GET /policy does."""
        cfg = self.cfg
        remote = self.client_address[0] if self.client_address else "?"
        search = dict(cfg.get("search") or {})
        changed = []
        problems = []

        if "provider" in payload:
            provider = str(payload.get("provider") or "").lower()
            if provider not in agent_tools.SEARCH_PROVIDERS:
                return self._error(HTTPStatus.BAD_REQUEST,
                                   "search.provider must be one of "
                                   + ", ".join(agent_tools.SEARCH_PROVIDERS))
            search["provider"] = provider
            changed.append("provider")

        for name in ("searxng_url", "api_key", "language"):
            if name in payload:
                search[name] = str(payload.get(name) or "")
                changed.append(name)

        if "api_key" in payload:
            key = str(payload.get("api_key") or "")
            target = str(payload.get("provider") or "").lower()
            if target in ("tavily", "brave", "serper", "exa", "firecrawl"):
                existing_keys = search.get("keys")
                keys = dict(existing_keys) if isinstance(existing_keys, dict) else {}
                if key:
                    keys[target] = key
                else:
                    keys.pop(target, None)
                search["keys"] = keys
                search["api_key"] = (cfg.get("search") or {}).get("api_key", "")

        if "max_results" in payload:
            try:
                search["max_results"] = max(1, min(20, int(payload.get("max_results"))))
                changed.append("max_results")
            except (TypeError, ValueError):
                problems.append("max_results must be a number from 1 to 20")

        if "timeout" in payload:
            try:
                search["timeout"] = max(3, min(60, int(payload.get("timeout"))))
                changed.append("timeout")
            except (TypeError, ValueError):
                problems.append("timeout must be a number from 3 to 60")

        if "safe_search" in payload:
            search["safe_search"] = payload.get("safe_search")
            changed.append("safe_search")

        if problems:
            return self._error(HTTPStatus.BAD_REQUEST, "; ".join(problems))
        if not changed:
            return self._error(HTTPStatus.BAD_REQUEST,
                               "nothing to change: send provider, searxng_url, "
                               "api_key, max_results, timeout, safe_search or language")

        cfg["search"] = search
        saved, save_error = save_state(cfg)
        reported = [name for name in changed if name != "api_key"] + \
            (["api_key"] if "api_key" in changed else [])
        self.audit.record({
            "event": "config_search",
            "remote": remote,
            "changed": reported,
            "provider": search.get("provider"),
        })

        settings = agent_tools.search_config(cfg)
        body = {
            "search": {
                "provider": settings["provider"],
                "max_results": settings["max_results"],
                "timeout": settings["timeout"],
                "has_key": bool(agent_tools.provider_key(settings, settings["provider"])),
                "searxng_url": settings["searxng_url"],
            },
            "changed": reported,
            "saved": saved,
        }
        if not saved:
            body["note"] = ("changed for this run only: the state file could not be "
                            "written (" + str(save_error) + "), so it resets on restart")
        self._send_json(HTTPStatus.OK, body)

    def _file_download(self, path):
        """Stream one file from this machine to the e-reader.

        The reader taps "send to this reader" on a file it browsed. The file
        is written straight to storage on the device (its download path never
        loads the file into memory), so there is no 3 MB JSON cap here, only
        the policy's max_download_bytes: books are megabytes, a mistaken video
        is not. Every refusal is still a JSON sentence, so the reader can say
        why, and the transfer is audited with its size, never its contents.
        """
        remote = self.client_address[0] if self.client_address else "?"
        try:
            info = agent_tools.describe_file(self.cfg, path)
        except agent_tools.ToolError as exc:
            self.audit.record({"event": "files_download", "decision": "denied",
                               "reason": str(exc), "remote": remote,
                               "request": str(path)})
            return self._error(HTTPStatus.BAD_REQUEST, str(exc))
        except Exception as exc:  # noqa: BLE001 - never leak a traceback
            self.audit.record({"event": "files_download", "decision": "failed",
                               "reason": str(exc), "remote": remote,
                               "request": str(path)})
            return self._error(HTTPStatus.INTERNAL_SERVER_ERROR,
                               "the bridge hit an unexpected error: " + str(exc))
        name = info["name"]
        encoded = urllib.parse.quote(name, safe="")

        self.audit.record({
            "event": "files_download",
            "decision": "allowed",
            "remote": remote,
            "request": str(path),
            "filename": name,
            "bytes": info["size"],
        })
        self.send_response(HTTPStatus.OK)
        self.send_header("Content-Type",
                         mimetypes.guess_type(name)[0] or "application/octet-stream")
        self.send_header("Content-Length", str(info["size"]))
        self.send_header("Content-Disposition", download_disposition(name))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-KOShell-Bridge", VERSION)
        self.send_header("X-KOShell-Filename", encoded)
        self.send_header("X-KOShell-Size", str(info["size"]))
        self.end_headers()
        try:
            with open(info["absolute_path"], "rb") as handle:
                while True:
                    chunk = handle.read(65536)
                    if not chunk:
                        break
                    self.wfile.write(chunk)
        except (BrokenPipeError, ConnectionResetError):
            pass
        except OSError as exc:
            # Headers are already sent; the reader sees a short file and its
            # byte count will not match, which is how a cut transfer is told.
            print("KOShell bridge: download cut short for " + name + ": " + str(exc),
                  file=sys.stderr)

    def _project_zip(self, path):
        """Zip one project folder or file (inside allowed_dirs) and stream it back.

        The e-reader asks for this when the reader taps "send to e-reader":
        the whole project travels as one bounded download, which the plugin
        unpacks on its own storage for review. The folder or file must be one the
        bridge may already touch — this endpoint never widens the rules.
        """
        try:
            root = agent_tools.resolve_path(path, self.cfg)
        except ToolError as exc:
            return self._error(HTTPStatus.FORBIDDEN, str(exc))
        if not os.path.isfile(root) and not os.path.isdir(root):
            return self._error(HTTPStatus.BAD_REQUEST, "not a file or directory: " + str(path))
        return self._zip_and_send(root)

    def _zip_and_send(self, root):
        """Build a bounded on-disk archive, then send it to the reader."""
        import shutil
        import zipfile

        cap = self.cfg.get("max_download_bytes", MAX_DOWNLOAD_BYTES)
        archive_name = (os.path.basename(root) or "project") + ".zip"
        directory = root if os.path.isdir(root) else os.path.dirname(root)
        files = source_size = 0

        def admitted(path):
            if os.path.islink(path):
                return False
            try:
                agent_tools.resolve_path(path, self.cfg)
            except ToolError:
                return False
            return True

        def entries():
            if root != directory:
                yield root
                return
            for current, dirnames, names in os.walk(root):
                dirnames[:] = [name for name in dirnames
                               if name not in (".git", "node_modules", "__pycache__")
                               and admitted(os.path.join(current, name))]
                for name in sorted(names):
                    path = os.path.join(current, name)
                    if admitted(path):
                        yield path

        with tempfile.TemporaryFile() as buffer:
            try:
                with zipfile.ZipFile(buffer, "w", zipfile.ZIP_DEFLATED) as archive:
                    for path in entries():
                        details = os.stat(path, follow_symlinks=False)
                        if not stat.S_ISREG(details.st_mode):
                            continue
                        source_size += details.st_size
                        if source_size > cap or buffer.tell() > cap:
                            break
                        archive.write(path, os.path.relpath(path, directory))
                        files += 1
                size = buffer.tell()
            except OSError as error:
                return self._error(HTTPStatus.BAD_REQUEST, "could not zip the project: " + str(error))

            if source_size > cap or size > cap:
                return self._error(HTTPStatus.BAD_REQUEST,
                                   "this project exceeds the bridge's download limit ("
                                   + str(cap) + " bytes); send a smaller folder")
            self.audit.record({
                "event": "project_zip",
                "path": root,
                "files": files,
                "bytes": size,
                "remote": self.client_address[0] if self.client_address else "?",
            })
            self.send_response(HTTPStatus.OK)
            self.send_header("Content-Type", "application/zip")
            self.send_header("Content-Length", str(size))
            self.send_header("Content-Disposition", download_disposition(archive_name))
            self.send_header("Cache-Control", "no-store")
            self.send_header("X-KOShell-Bridge", VERSION)
            self.end_headers()
            try:
                buffer.seek(0)
                shutil.copyfileobj(buffer, self.wfile)
            except (BrokenPipeError, ConnectionResetError):
                pass

    def _dirs(self, path, show_hidden=False):
        """The subdirectories of one directory, for the reader's folder picker.

        Readable over GET so the same call can be tried with curl before the
        reader is set up, exactly like /search and /fetch.
        """
        try:
            listing = agent_tools.list_dirs(self.cfg, path, show_hidden)
        except agent_tools.ToolError as exc:
            remote = self.client_address[0] if self.client_address else "?"
            self.audit.record({"event": "list_dirs", "decision": "denied",
                               "reason": str(exc), "remote": remote,
                               "request": path})
            return self._error(HTTPStatus.BAD_REQUEST, str(exc))
        self._send_json(HTTPStatus.OK, listing)

    def _config_workspace(self, payload):
        """Point the AI's working directory at a folder the reader picked.

        The reader chooses; this machine decides whether the choice is allowed,
        keeps it in the state file, and answers with the directory now in force
        — plus what it was before, so the screen can say what changed.
        """
        cfg = self.cfg
        remote = self.client_address[0] if self.client_address else "?"
        if "cwd" not in payload:
            return self._error(HTTPStatus.BAD_REQUEST,
                               "send the directory in \"cwd\"")
        try:
            result = agent_tools.set_workspace(cfg, payload.get("cwd"))
        except agent_tools.ToolError as exc:
            self.audit.record({"event": "config_workspace", "decision": "denied",
                               "reason": str(exc), "remote": remote,
                               "request": payload.get("cwd")})
            return self._error(HTTPStatus.BAD_REQUEST, str(exc))

        saved, save_error = save_state(cfg)
        self.audit.record({
            "event": "config_workspace",
            "remote": remote,
            "cwd": result["cwd"],
            "previous": result["previous"],
            "saved": saved,
        })
        body = {
            "cwd": result["cwd"],
            "relative": result["relative"],
            "previous": result["previous"],
            "changed": result["changed"],
            "allowed_dirs": result["allowed_dirs"],
            "saved": saved,
        }
        if not saved:
            body["note"] = ("changed for this run only: the state file could not be "
                            "written (" + str(save_error) + "), so it resets on restart")
        self._send_json(HTTPStatus.OK, body)

    # -- sessions ---------------------------------------------------------
    def _sessions_save(self, payload):
        """One finished session, stored on the machine: the durable copy the
        reader re-reads as rendered text, so its own flash and CPU are never
        the ones paying for a long chat."""
        record, error = self.sessions.save(payload or {})
        if error:
            return self._error(HTTPStatus.BAD_REQUEST, error)
        self.audit.record({"event": "session_save", "decision": "allowed",
                           "session_id": record["id"]})
        return self._send_json(HTTPStatus.OK, {"id": record["id"], "saved": True})

    def _sessions_read(self, query):
        session_id = str((query.get("id") or [""])[0]).strip()
        if not SESSION_ID_RE.fullmatch(session_id):
            return self._error(HTTPStatus.BAD_REQUEST, "send a valid session ID")
        body, error = self.sessions.read(session_id,
                                        self._int_param(query, "max_chars",
                                                        SESSION_TEXT_CHARS))
        if error:
            return self._error(HTTPStatus.NOT_FOUND, error)
        return self._send_json(HTTPStatus.OK, body)

    def _sessions_delete(self, payload):
        session_id = str((payload or {}).get("id") or "").strip()
        if not SESSION_ID_RE.fullmatch(session_id):
            return self._error(HTTPStatus.BAD_REQUEST, "send a valid session ID")
        try:
            removed = self.sessions.delete(session_id)
        except OSError as error:
            return self._error(HTTPStatus.INTERNAL_SERVER_ERROR, "could not delete chat: " + str(error))
        self.audit.record({"event": "session_delete", "decision": "allowed",
                           "session_id": session_id, "removed": removed})
        return self._send_json(HTTPStatus.OK, {"id": session_id, "deleted": True})

    def do_PUT(self):
        self._error(HTTPStatus.METHOD_NOT_ALLOWED,
                    "this bridge only serves GET and POST")

    def do_DELETE(self):
        self._error(HTTPStatus.METHOD_NOT_ALLOWED,
                    "this bridge only serves GET and POST")


def download_disposition(name: str) -> str:
    """Use an ASCII fallback while preserving Unicode in filename*."""
    safe_name = re.sub(r'[\x00-\x1f\x7f-\U0010ffff"\\]', "_", name)
    encoded = urllib.parse.quote(name, safe="")
    return f'attachment; filename="{safe_name}"; filename*=UTF-8\'\'{encoded}'


def clamp_timeout(value, cfg: dict) -> int:
    try:
        seconds = int(value)
    except (TypeError, ValueError):
        # Never hand back the unusable value itself: a policy timeout of
        # "abc"/null would otherwise wedge the job in process.wait().
        try:
            return max(MIN_TIMEOUT, min(MAX_TIMEOUT, int(cfg["timeout"])))
        except (TypeError, ValueError, KeyError):
            return DEFAULT_TIMEOUT
    return max(MIN_TIMEOUT, min(MAX_TIMEOUT, seconds))


# ---------------------------------------------------------------------------
# Server assembly
# ---------------------------------------------------------------------------

class BridgeServer(ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True


def build_server(cfg: dict, token: str = "", auth_required: bool = True,
                 host: str = "127.0.0.1", port: int = DEFAULT_PORT, audit=None):
    """Create a listening bridge. Split out so tests can bind port 0."""
    audit = audit or AuditLog(cfg.get("audit_log", ""))
    jobs = JobManager(cfg, audit)
    sessions = SessionStore(sessions_dir_path(cfg))
    handler = type("BoundBridgeHandler", (BridgeHandler,), {
        "cfg": cfg,
        "jobs": jobs,
        "audit": audit,
        "sessions": sessions,
        "checkpoints": agent_tools.Checkpoints(str(sessions.root / ".file-undo"), max_entries=60),
        "token": token,
        "auth_required": bool(auth_required),
    })
    server = BridgeServer((host, port), handler)
    server.jobs = jobs
    server.audit = audit
    server.sessions = sessions
    return server


def guess_lan_ip() -> str:
    """The address another device on the LAN would reach this machine on."""
    import socket as socketlib
    probe = socketlib.socket(socketlib.AF_INET, socketlib.SOCK_DGRAM)
    try:
        # A UDP connect sends no packets; it only asks the routing table.
        probe.connect(("8.8.8.8", 80))
        return probe.getsockname()[0]
    except OSError:
        return "127.0.0.1"
    finally:
        probe.close()


def apply_overrides(cfg: dict, args) -> dict:
    """The command line over the policy file, for one-off runs."""
    if args.cwd:
        cfg["cwd"] = os.path.realpath(os.path.expanduser(args.cwd))
        if cfg["cwd"] not in cfg["allowed_dirs"]:
            cfg["allowed_dirs"].append(cfg["cwd"])
    if args.shell:
        cfg["shell"] = args.shell
    if args.mode:
        cfg["mode"] = args.mode
    if args.timeout is not None:
        cfg["timeout"] = clamp_timeout(args.timeout, cfg)
    if args.max_output_bytes is not None:
        cfg["max_output_bytes"] = max(1024, int(args.max_output_bytes))
    if args.max_download_bytes is not None:
        cfg["max_download_bytes"] = max(1024, min(
            agent_tools.DOWNLOAD_CEILING_BYTES, int(args.max_download_bytes)))
    if args.allow:
        cfg["allow"] = list(args.allow)
    if args.deny:
        cfg["deny"] = list(args.deny)
    if args.allow_sudo:
        cfg["allow_sudo"] = True
    if args.no_network:
        cfg["allow_network"] = False
    if args.audit_log:
        cfg["audit_log"] = args.audit_log
    if args.sessions_dir:
        cfg["sessions_dir"] = args.sessions_dir
    return cfg


# ---------------------------------------------------------------------------
# Command line
# ---------------------------------------------------------------------------

def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="shell_bridge.py",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        description=(
            "KOShell bridge: the machine the KOShell KOReader plugin runs\n"
            "terminal commands on. Standard library only, like the KOReader\n"
            "print bridge."),
        epilog=(
            "examples:\n"
            "  ./shell_bridge.py --host 0.0.0.0 --token-file ~/.koshell-token\n"
            "  ./shell_bridge.py --config koshell-policy.json --cwd ~/project\n"
            "  ./shell_bridge.py --mode strict --allow '^df' --allow '^ls'\n"))
    parser.add_argument("--host", default="127.0.0.1",
                        help="interface to listen on (default: 127.0.0.1; 0.0.0.0 for the LAN)")
    parser.add_argument("--port", type=int, default=DEFAULT_PORT,
                        help="port to listen on (default: " + str(DEFAULT_PORT) + ")")
    parser.add_argument("--token", help="shared token the plugin must present")
    parser.add_argument("--token-file", help="file holding the token (one line)")
    parser.add_argument("--no-auth", action="store_true",
                        help="serve without a token; only sane on localhost")
    parser.add_argument("--config", help="JSON policy file (see koshell-policy.json)")
    parser.add_argument("--cwd", help="default working directory for commands")
    parser.add_argument("--shell", help="shell to run commands with (default: /bin/bash)")
    parser.add_argument("--mode", choices=MODES, help="strict, denylist or unrestricted")
    parser.add_argument("--timeout", type=int, help="default per-command timeout, seconds")
    parser.add_argument("--max-output-bytes", type=int, dest="max_output_bytes",
                        help="bytes of output handed over per stream")
    parser.add_argument("--max-download-bytes", type=int, dest="max_download_bytes",
                        help="largest file one /files/download may send")
    parser.add_argument("--allow", action="append", metavar="REGEX",
                        help="allow rule (repeatable); replaces the file's list")
    parser.add_argument("--deny", action="append", metavar="REGEX",
                        help="deny rule (repeatable); replaces the file's list")
    parser.add_argument("--allow-sudo", action="store_true", dest="allow_sudo",
                        help="permit sudo/su/doas (off by default)")
    parser.add_argument("--no-network", action="store_true", dest="no_network",
                        help="refuse curl, wget, ssh, nc and friends")
    parser.add_argument("--audit-log", dest="audit_log",
                        help="JSONL file to append every decision to")
    parser.add_argument("--sessions-dir", dest="sessions_dir",
                        help="directory for the reader's saved sessions "
                             "(default: ~/.local/state/koshell-bridge/sessions)")
    parser.add_argument("--allow-unrestricted", action="store_true", dest="allow_unrestricted",
                        help="required in addition to --mode unrestricted")
    parser.add_argument("--version", action="store_true", help="print the version and exit")
    return parser


def main(argv=None) -> int:
    args = build_parser().parse_args(argv)
    if args.version:
        print("KOShell bridge " + VERSION)
        return 0

    cfg = apply_overrides(load_config(args.config), args)
    token = resolve_token(cfg, args.token, args.token_file)
    auth_required = not args.no_auth

    if not auth_required:
        try:
            address = socket.gethostbyname(args.host)
            loopback = ipaddress.ip_address(address).is_loopback
        except OSError:
            loopback = False
        if not loopback:
            print("KOShell bridge: --no-auth requires a loopback address", file=sys.stderr)
            return 2
        args.host = address

    if auth_required and not token:
        print("KOShell bridge: refusing to start without a token.\n"
              "  Create one:  openssl rand -hex 24 > ~/.koshell-token"
              " && chmod 600 ~/.koshell-token\n"
              "  Then run:    ./shell_bridge.py --token-file ~/.koshell-token\n"
              "  Or put \"token\" in your policy file."
              " For localhost-only use, pass --no-auth.",
              file=sys.stderr)
        return 2

    if cfg["mode"] == "unrestricted" and not (args.allow_unrestricted
                                             or cfg.get("allow_unrestricted")):
        print("KOShell bridge: mode \"unrestricted\" also needs --allow-unrestricted,\n"
              "so it is never reached by accident. (It can also be set by hand in\n"
              "the policy file as \"allow_unrestricted\": true.)", file=sys.stderr)
        return 2

    server = build_server(cfg, token, auth_required, args.host, args.port)
    port = server.server_address[1]
    bound_host = str(server.server_address[0])
    reader_host = guess_lan_ip() if bound_host == "0.0.0.0" else bound_host

    print("KOShell bridge " + VERSION + " listening on "
          + str(server.server_address[0]) + ":" + str(port))
    print("  plugin URL   http://" + reader_host + ":" + str(port))
    print("  mode         " + cfg["mode"]
          + ("  (" + cfg["description"] + ")" if cfg["description"] else ""))
    print("  working in   " + cfg["cwd"] + "   shell " + cfg["shell"])
    print("  limits       timeout " + str(cfg["timeout"]) + "s, "
          + str(cfg["max_output_bytes"]) + " bytes per stream, "
          + str(cfg["max_concurrent_jobs"]) + " commands at once")
    print("  sudo         " + ("allowed" if cfg["allow_sudo"] else "refused")
          + "      network " + ("allowed" if cfg["allow_network"] else "refused"))
    print("  audit log    " + (cfg["audit_log"] or "(memory only; add --audit-log)"))
    print("  sessions     " + str(sessions_dir_path(cfg)))
    print("  token        " + ("required" if auth_required else "NOT REQUIRED"))
    if not auth_required:
        print("  WARNING      anyone who can reach this port can run commands. "
              "Keep it on localhost or behind a firewall.")
    elif str(server.server_address[0]) in ("0.0.0.0", "::"):
        print("  note         reachable from your network: keep it on a trusted LAN or a VPN, "
              "and never port-forward it.")
    print("  commands run as uid " + str(os.getuid() if hasattr(os, "getuid") else -1)
          + " on " + platform.node() + " (not root unless you started it as root)")
    print("  press Ctrl-C to stop", flush=True)

    try:
        server.serve_forever(poll_interval=0.5)
    except KeyboardInterrupt:
        print("\nKOShell bridge: stopping")
    finally:
        server.shutdown()
        server.server_close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
