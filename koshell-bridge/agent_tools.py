#!/usr/bin/env python3
"""File and web capabilities for the KOShell bridge: the agent's hands and eyes.

The bridge process exposes these over HTTP (see shell_bridge.py). They are kept
apart from the server so they can be tested as plain functions:

    python3 -m unittest discover -s tests

Standard library only, like the bridge itself. Every function raises ToolError
with a plain sentence when it refuses or fails, and every one takes the bridge's
policy dictionary, so the same allow/deny rules and directory limits apply as
for commands.
"""

from __future__ import annotations

import fnmatch
import hashlib
import html
import ipaddress
import json
import os
import re
import shutil
import socket
import stat
import threading
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid
import zlib
from pathlib import Path
from html.parser import HTMLParser

VERSION = "1.12.0"

MAX_READ_BYTES = 512 * 1024
MAX_LIST_ENTRIES = 500
MAX_SEARCH_FILES = 5000
MAX_SEARCH_RESULTS = 200
MAX_WRITE_BYTES = 4 * 1024 * 1024
MAX_FETCH_BYTES = 2 * 1024 * 1024
MAX_FETCH_CHARS = 200 * 1024
# Sending a file from this machine to the e-reader (GET /files/download).
# Books and documents on the reader are small; a generous default with a
# hard ceiling: the reader's flash and the Wi-Fi moment should not be spent
# on an accidental 2 GB video file. The policy can narrow it, never above
# the ceiling.
MAX_DOWNLOAD_BYTES = 50 * 1024 * 1024
DOWNLOAD_CEILING_BYTES = 200 * 1024 * 1024
FETCH_TIMEOUT = 25
USER_AGENT = ("KOShellBridge/" + VERSION
              + " (+https://github.com/myviscariaalc-droid/koshell.koplugin)")

SEARCH_PROVIDERS = ("none", "searxng", "tavily", "brave", "serper", "exa",
                    "firecrawl", "duckduckgo")

# Never walked over by list/search: huge and never interesting to an agent.
SKIP_DIR_NAMES = {
    ".git", ".hg", ".svn", "node_modules", "__pycache__", ".venv", "venv",
    ".mypy_cache", ".pytest_cache", ".ruff_cache", ".tox", ".cache", "dist",
    "build", ".idea", ".vscode",
}


class ToolError(Exception):
    """A refusal or failure whose message is meant for the reader and the model."""


# ---------------------------------------------------------------------------
# Paths
# ---------------------------------------------------------------------------

def is_inside(candidate: str, allowed: str) -> bool:
    """Is candidate at or below one allowed root?

    The filesystem root is its own edge case: "/" + "/" is "//", and
    "/home/pi" never starts with it. allowed_dirs ["/"] therefore means the
    whole filesystem (deny rules still apply), so the answer there is any
    absolute path.
    """
    root = os.path.realpath(allowed).rstrip("/") or "/"
    if root == "/":
        return candidate.startswith("/")
    return candidate == root or candidate.startswith(root + "/")


def resolve_path(requested, cfg: dict, for_write: bool = False) -> str:
    """Turn a request into an absolute path inside the bridge's directories.

    Refuses anything outside allowed_dirs (after resolving symlinks, so a link
    cannot escape), anything matching a deny rule, and any write when writes are
    switched off.
    """
    if not isinstance(requested, str) or not requested.strip():
        raise ToolError("no path was given")
    text = os.path.expanduser(requested.strip())
    if "\x00" in text:
        raise ToolError("that path contains a NUL byte")
    if not os.path.isabs(text):
        text = os.path.join(cfg["cwd"], text)
    candidate = os.path.realpath(text)

    inside = any(is_inside(candidate, allowed) for allowed in cfg["allowed_dirs"])
    if not inside:
        raise ToolError(
            "that path is outside the directories this bridge may touch ("
            + ", ".join(cfg["allowed_dirs"]) + ")")

    for pattern in cfg.get("deny") or []:
        if re.search(pattern, candidate):
            raise ToolError("that path matches a deny rule: " + pattern)

    if for_write and not cfg.get("allow_writes", True):
        raise ToolError("this bridge is read-only (allow_writes is off in its policy)")

    return candidate


def relative(path: str, cfg: dict) -> str:
    for allowed in cfg["allowed_dirs"]:
        root = os.path.realpath(allowed).rstrip("/") or "/"
        if path == root:
            return "."
        if root == "/":
            if path.startswith("/"):
                return path[1:] or "."
            continue
        if path.startswith(root + "/"):
            return path[len(root) + 1:]
    return path


# ---------------------------------------------------------------------------
# The working directory: browsing for one, and choosing one
# ---------------------------------------------------------------------------

def list_dirs(cfg: dict, path=None, show_hidden: bool = False) -> dict:
    """The subdirectories of one directory, for the reader's folder picker.

    Only directories are returned, because a working directory is the only
    thing this list is for. Every candidate goes through resolve_path, so the
    reader cannot browse outside allowed_dirs, into a denied path, or through a
    symlink that leaves them; such entries are left out rather than failing the
    whole listing, and counted in "skipped" so the screen can say so.
    """
    here = resolve_path(path or cfg["cwd"], cfg)
    if not os.path.isdir(here):
        raise ToolError("that is not a directory: " + here)

    try:
        names = sorted(os.listdir(here), key=str.lower)
    except OSError as exc:
        raise ToolError("that directory cannot be read: " + str(exc))

    dirs = []
    skipped = 0
    for name in names:
        if not show_hidden and name.startswith("."):
            skipped += 1
            continue
        full = os.path.join(here, name)
        if not os.path.isdir(full):
            continue
        try:
            inside = resolve_path(full, cfg)
        except ToolError:
            skipped += 1
            continue
        dirs.append({
            "name": name,
            "path": inside,
            "relative": relative(inside, cfg),
            "readable": os.access(inside, os.R_OK | os.X_OK),
        })
        if len(dirs) >= MAX_LIST_ENTRIES:
            skipped += 1
            break

    # The way up, offered only while it stays inside the bridge's directories.
    parent = None
    above = os.path.dirname(here.rstrip("/")) or "/"
    if above != here:
        try:
            parent = resolve_path(above, cfg)
        except ToolError:
            parent = None

    return {
        "path": here,
        "relative": relative(here, cfg),
        "parent": parent,
        "dirs": dirs,
        "count": len(dirs),
        "skipped": skipped,
        "allowed_dirs": list(cfg["allowed_dirs"]),
        "is_workspace": here == os.path.realpath(cfg["cwd"]),
    }


def set_workspace(cfg: dict, path) -> dict:
    """Point the AI's working directory at a folder the reader chose.

    Exactly the rules that apply to a path anywhere else apply here: it must be
    inside allowed_dirs (symlinks resolved), not match a deny rule, and be a
    directory this user can enter. A directory outside those limits is refused
    with a sentence saying so, rather than quietly widening the bridge's reach.

    The change takes effect immediately, so the AI's next command runs there;
    the caller stores it so it survives a restart.
    """
    if not isinstance(path, str) or not path.strip():
        raise ToolError("no directory was given")
    chosen = resolve_path(path, cfg)
    if not os.path.isdir(chosen):
        raise ToolError("that is not a directory: " + chosen)
    if not os.access(chosen, os.R_OK | os.X_OK):
        raise ToolError("the user the bridge runs as cannot enter that directory: "
                        + chosen)
    previous = cfg["cwd"]
    cfg["cwd"] = chosen
    return {
        "cwd": chosen,
        "relative": relative(chosen, cfg),
        "previous": previous,
        "changed": chosen != previous,
        "allowed_dirs": list(cfg["allowed_dirs"]),
    }


def entry_for(path: str, cfg: dict) -> dict:
    try:
        info = os.lstat(path)
    except OSError as exc:
        raise ToolError("cannot read " + path + ": " + str(exc))
    mode = info.st_mode
    if stat.S_ISDIR(mode):
        kind = "dir"
    elif stat.S_ISLNK(mode):
        kind = "link"
    else:
        kind = "file"
    return {
        "name": os.path.basename(path),
        "path": relative(path, cfg),
        "absolute_path": path,
        "type": kind,
        "size": info.st_size if kind == "file" else None,
        "modified": int(info.st_mtime),
        "mode": oct(stat.S_IMODE(mode)),
    }


# ---------------------------------------------------------------------------
# Files: list, read, write, edit, search, mkdir, remove
# ---------------------------------------------------------------------------

def list_directory(cfg: dict, path=None, recursive: bool = False, depth: int = 2,
                   show_hidden: bool = False) -> dict:
    root = resolve_path(path or cfg["cwd"], cfg)
    if not os.path.isdir(root):
        raise ToolError("not a directory: " + root)
    try:
        depth = max(1, min(6, int(depth)))
    except (TypeError, ValueError):
        depth = 2

    entries = []
    state = {"truncated": False}
    visited = {os.path.realpath(root)}

    def walk(directory, level):
        try:
            names = sorted(os.listdir(directory))
        except OSError as exc:
            entries.append({"name": os.path.basename(directory) or directory,
                            "path": relative(directory, cfg), "type": "error",
                            "error": str(exc)})
            return
        for name in names:
            if state["truncated"]:
                return
            if not show_hidden and name.startswith("."):
                continue
            full = os.path.join(directory, name)
            if os.path.isdir(full) and name in SKIP_DIR_NAMES:
                continue
            # Every entry is checked, not just the root: a deny rule or a
            # symlink leaving allowed_dirs must not be bypassed by listing
            # the parent and recursing into it.
            try:
                resolved = resolve_path(full, cfg)
            except ToolError:
                continue
            if len(entries) >= MAX_LIST_ENTRIES:
                state["truncated"] = True
                return
            entries.append(entry_for(full, cfg))
            if recursive and level < depth and os.path.isdir(full):
                real = os.path.realpath(full)
                if real not in visited:
                    visited.add(real)
                    walk(resolved, level + 1)

    walk(root, 1)
    truncated = state["truncated"]
    return {
        "path": relative(root, cfg),
        "absolute_path": root,
        "recursive": bool(recursive),
        "entries": entries,
        "count": len(entries),
        "truncated": truncated,
        "note": ("the listing stopped at " + str(MAX_LIST_ENTRIES)
                 + " entries; list a subdirectory or drop recursion")
                if truncated else "",
    }


def looks_binary(raw: bytes) -> bool:
    sample = raw[:8192]
    if not sample:
        return False
    if b"\x00" in sample:
        return True
    printable = sum(1 for byte in sample if 32 <= byte < 127 or byte in (9, 10, 13) or byte > 127)
    return printable / len(sample) < 0.8


def read_file(cfg: dict, path, offset: int = 0, limit=None) -> dict:
    target = resolve_path(path, cfg)
    if os.path.isdir(target):
        raise ToolError("that path is a directory; use list_dir to see inside it")
    if not os.path.exists(target):
        raise ToolError("there is no file at " + target)
    if not os.path.isfile(target):
        # A FIFO or device would block the handler thread on open.
        raise ToolError("that path is not a regular file: " + target)
    try:
        size = os.path.getsize(target)
    except OSError as exc:
        raise ToolError("cannot read " + target + ": " + str(exc))

    cap = cfg.get("max_read_bytes", MAX_READ_BYTES)
    try:
        offset = max(0, int(offset or 0))
    except (TypeError, ValueError):
        offset = 0
    try:
        wanted = int(limit) if limit else cap
    except (TypeError, ValueError):
        wanted = cap
    wanted = max(1, min(cap, wanted))

    with open(target, "rb") as handle:
        handle.seek(min(offset, size))
        raw = handle.read(wanted)

    start = min(offset, size)
    next_offset = min(start + len(raw), size)
    more = next_offset < size
    if looks_binary(raw):
        return {
            "path": relative(target, cfg), "absolute_path": target, "size": size,
            "offset": start, "next_offset": next_offset, "truncated": more,
            "binary": True, "content": "", "lines": 0,
            "note": ("this file looks binary; use run_shell with file, xxd or "
                     "strings to inspect it"),
        }
    content = raw.decode("utf-8", errors="replace")
    return {
        "path": relative(target, cfg),
        "absolute_path": target,
        "size": size,
        "offset": start,
        "next_offset": next_offset,
        "truncated": more,
        "binary": False,
        "content": content,
        "lines": content.count("\n") + (1 if content and not content.endswith("\n") else 0),
        "note": ("this is bytes " + str(start) + "-" + str(next_offset) + " of " + str(size)
                 + "; read again with offset=" + str(next_offset) + " for the rest")
                if more else "",
    }


def describe_file(cfg: dict, path) -> dict:
    """Everything the downloader needs about one file to be sent, and its
    refusals in plain sentences.

    A download is a read, so it shares resolve_path with the other file tools:
    inside allowed_dirs, deny rules honoured, symlinks that leave the area
    refused. A directory, a missing file or a file past the policy's
    max_download_bytes is refused rather than started and cut off half way.
    """
    target = resolve_path(path, cfg)
    if os.path.isdir(target):
        raise ToolError("that path is a folder; use list_dir to see inside it, "
                        "or send the folder as a zip via /project/zip")
    if not os.path.exists(target):
        raise ToolError("there is no file at " + target)
    if not os.path.isfile(target):
        raise ToolError("that path is not a file: " + target)
    try:
        size = os.path.getsize(target)
    except OSError as exc:
        raise ToolError("cannot read " + target + ": " + str(exc))
    cap = cfg.get("max_download_bytes", MAX_DOWNLOAD_BYTES)
    try:
        cap = max(1024, min(DOWNLOAD_CEILING_BYTES, int(cap)))
    except (TypeError, ValueError):
        cap = MAX_DOWNLOAD_BYTES
    if size > cap:
        raise ToolError(
            "that file is " + str(size) + " bytes, over this bridge's "
            "max_download_bytes (" + str(cap) + "); send a smaller file or "
            "ask the operator to raise it in the policy file")
    if not os.access(target, os.R_OK):
        raise ToolError("the user the bridge runs as cannot read that file: "
                        + target)
    return {
        "path": relative(target, cfg),
        "absolute_path": target,
        "name": os.path.basename(target) or "file",
        "size": size,
        "max_download_bytes": cap,
    }


def _record(checkpoint, path: str, tool: str):
    """Ask the bridge for a checkpoint. Never let bookkeeping break the write."""
    if checkpoint is None:
        return None
    try:
        outcome = checkpoint(path, tool)
    except Exception as exc:  # noqa: BLE001 - reported, not raised
        return {"recorded": False,
                "note": "no checkpoint could be recorded: " + str(exc)}
    if isinstance(outcome, dict):
        return outcome
    return {"recorded": bool(outcome)}


def _previous_text(path: str, limit: int = MAX_WRITE_BYTES):
    """The old text of a file, for a diff. None when there is nothing usable."""
    try:
        if not os.path.isfile(path):
            return None
        with open(path, "rb") as handle:
            raw = handle.read(limit)
    except OSError:
        return None
    if looks_binary(raw):
        return None
    return raw.decode("utf-8", errors="replace")


def write_file(cfg: dict, path, content, mode: str = "overwrite", checkpoint=None) -> dict:
    """Create or change one file.

    mode "overwrite" replaces the file, "append" adds to the end, "create" only
    works when the file does not exist yet (so the agent cannot clobber
    something it never read).
    """
    if not isinstance(content, str):
        raise ToolError("the file content is required and must be a string; use an explicit empty string to empty a file")
    payload = content.encode("utf-8")
    if len(payload) > MAX_WRITE_BYTES:
        raise ToolError("that content is larger than this bridge will write ("
                        + str(MAX_WRITE_BYTES) + " bytes)")
    if mode is None or mode == "":
        mode = "overwrite"
    if not isinstance(mode, str):
        raise ToolError("mode must be overwrite, append or create")
    mode = mode.lower()
    if mode not in ("overwrite", "append", "create"):
        raise ToolError("mode must be overwrite, append or create")

    target = resolve_path(path, cfg, for_write=True)
    if os.path.isdir(target):
        raise ToolError("that path is a directory, not a file")
    exists = os.path.exists(target)
    if exists and not os.path.isfile(target):
        raise ToolError("that path is not a regular file: " + target)
    if mode == "create" and exists:
        raise ToolError("that file already exists; use edit_file to change it")
    if not exists:
        parent = os.path.dirname(target)
        parent_dir = resolve_path(parent or cfg["cwd"], cfg, for_write=True)
        os.makedirs(parent_dir, exist_ok=True)

    before = os.path.getsize(target) if exists else 0
    old_text = _previous_text(target)
    checkpoint_note = _record(checkpoint, target, "write_file")

    flags = "ab" if mode == "append" else "wb"
    with open(target, flags) as handle:
        handle.write(payload)
    after = os.path.getsize(target)
    result = {
        "path": relative(target, cfg),
        "absolute_path": target,
        "mode": mode,
        "created": not exists,
        "bytes_written": len(payload),
        "size_before": before,
        "size_after": after,
        "lines": content.count("\n") + (1 if content and not content.endswith("\n") else 0),
    }
    if old_text is not None or not exists:
        result.update(diff_for(relative(target, cfg), old_text or "",
                               (old_text or "") + content if mode == "append" else content))
    if checkpoint_note:
        result["checkpoint"] = checkpoint_note
    return result



def file_revision(path, content):
    return hashlib.sha256(os.fsencode(path) + b"\x00" + content).hexdigest()


def replace_text_file(target, payload, expected):
    # Recheck after staging. A full disk must leave the original file intact.
    output = tempfile.NamedTemporaryFile(dir=os.path.dirname(target), delete=False)
    try:
        with output:
            output.write(payload)
            os.fchmod(output.fileno(), stat.S_IMODE(os.stat(target).st_mode))
        with open(target, "rb") as current:
            digest = hashlib.sha256(os.fsencode(target) + b"\x00")
            for chunk in iter(lambda: current.read(256 * 1024), b""):
                digest.update(chunk)
            if digest.hexdigest() != expected:
                raise ToolError("the file changed during review; preview it again")
        os.replace(output.name, target)
    finally:
        Path(output.name).unlink(missing_ok=True)


def edit_file(cfg: dict, path, find, replace, replace_all: bool = False, checkpoint=None,
              preview=False, expected_revision=None) -> dict:
    """Replace an exact string in a file.

    The find text must appear exactly once unless replace_all is set, so an
    ambiguous edit is refused instead of silently changing the wrong place.
    """
    if not isinstance(find, str) or find == "":
        raise ToolError("the text to find must not be empty")
    if not isinstance(replace, str):
        raise ToolError("the replacement text is required and must be a string; use an explicit empty string to remove the matched text")

    target = resolve_path(path, cfg, for_write=True)
    if not os.path.isfile(target):
        raise ToolError("there is no file at " + target)
    with open(target, "rb") as handle:
        raw = handle.read(MAX_WRITE_BYTES + 1)
    if len(raw) > MAX_WRITE_BYTES:
        raise ToolError("that file is too large to edit")
    if looks_binary(raw):
        raise ToolError("that file looks binary; edit_file only changes text files")
    try:
        text = raw.decode("utf-8")
    except UnicodeDecodeError:
        raise ToolError("edit_file needs UTF-8 text")
    revision = file_revision(target, raw)
    if expected_revision is not None and revision != expected_revision:
        raise ToolError("the file changed during review; preview it again")

    occurrences = text.count(find)
    if occurrences == 0:
        raise ToolError("that text does not appear in " + relative(target, cfg)
                        + "; read the file and copy the exact text, including indentation")
    if occurrences > 1 and not replace_all:
        raise ToolError("that text appears " + str(occurrences) + " times in "
                        + relative(target, cfg)
                        + "; include more surrounding lines to make it unique, or pass replace_all")

    updated = text.replace(find, replace) if replace_all else text.replace(find, replace, 1)
    payload = updated.encode("utf-8")
    if len(payload) > MAX_WRITE_BYTES:
        raise ToolError("the edited file would be larger than this bridge will write")

    changes = diff_for(relative(target, cfg), text, updated)
    if preview:
        return dict(changes, revision=revision, path=relative(target, cfg))
    checkpoint_note = _record(checkpoint, target, "edit_file")
    replace_text_file(target, payload, revision)
    result = {
        "path": relative(target, cfg),
        "absolute_path": target,
        "replacements": occurrences if replace_all else 1,
        "occurrences_found": occurrences,
        "size_before": len(raw),
        "size_after": len(payload),
    }
    result.update(changes)
    if checkpoint_note:
        result["checkpoint"] = checkpoint_note
    return result


def make_directory(cfg: dict, path, checkpoint=None) -> dict:
    target = resolve_path(path, cfg, for_write=True)
    existed = os.path.isdir(target)
    checkpoint_note = None if existed else _record(checkpoint, target, "make_directory")
    os.makedirs(target, exist_ok=True)
    result = {"path": relative(target, cfg), "absolute_path": target, "created": not existed}
    if checkpoint_note:
        result["checkpoint"] = checkpoint_note
    return result


def remove_path(cfg: dict, path, recursive: bool = False, checkpoint=None) -> dict:
    """Delete a file or a directory. Off unless the policy allows it.

    The previous content of a deleted file is checkpointed; a deleted directory
    is not snapshotted, and the result says so rather than implying the deletion
    can be undone.
    """
    if not cfg.get("allow_remove", False):
        raise ToolError("this bridge refuses deletions (allow_remove is off in its policy); "
                        "an operator can turn it on, or a command can be denied and explained")
    target = resolve_path(path, cfg, for_write=True)
    if target in [os.path.realpath(a).rstrip("/") or "/" for a in cfg["allowed_dirs"]]:
        raise ToolError("that is a root of this bridge's working area; refusing to delete it")
    if not os.path.exists(target):
        raise ToolError("there is nothing at " + target)
    checkpoint_note = _record(checkpoint, target, "remove_path")
    is_dir = os.path.isdir(target)
    if is_dir:
        if not recursive:
            raise ToolError("that is a directory; pass recursive=true to delete it and "
                            "everything in it")
        shutil.rmtree(target)
    else:
        os.remove(target)
    result = {"path": relative(target, cfg), "removed": True, "recursive": bool(recursive),
              "was_directory": is_dir}
    if checkpoint_note:
        result["checkpoint"] = checkpoint_note
    return result



def search_files(cfg: dict, pattern, path=None, regex: bool = False,
                 case_sensitive: bool = False, file_glob=None,
                 max_results: int = 60) -> dict:
    """Find text inside files, line by line, with clear caps.

    A plain-text pattern is searched literally (no surprises with regex
    metacharacters in a file path or a word like foo(1)); ask for regex=true when
    you mean a pattern.
    """
    if not isinstance(pattern, str) or pattern == "":
        raise ToolError("no search pattern was given")
    root = resolve_path(path or cfg["cwd"], cfg)
    try:
        max_results = max(1, min(MAX_SEARCH_RESULTS, int(max_results)))
    except (TypeError, ValueError):
        max_results = 60

    if regex:
        try:
            matcher = re.compile(pattern, 0 if case_sensitive else re.IGNORECASE)
        except re.error as exc:
            raise ToolError("that is not a valid regular expression: " + str(exc))
        test = matcher.search
    else:
        needle = pattern if case_sensitive else pattern.lower()
        test = (lambda line, needle=needle: needle in (line if case_sensitive else line.lower()))

    hits = []
    files_scanned = 0
    files_skipped_binary = 0
    stopped_early = False

    for directory, dirnames, filenames in os.walk(root):
        # Prune denied or escaping directories, not just the root: searching
        # a parent must not read what a deny rule protects below it.
        kept = []
        for name in sorted(dirnames):
            if name in SKIP_DIR_NAMES or name.startswith("."):
                continue
            try:
                resolve_path(os.path.join(directory, name), cfg)
            except ToolError:
                continue
            kept.append(name)
        dirnames[:] = kept
        for filename in sorted(filenames):
            if stopped_early or len(hits) >= max_results:
                stopped_early = True
                break
            if filename.startswith("."):
                continue
            if file_glob and not _matches_glob(filename, file_glob):
                continue
            full = os.path.join(directory, filename)
            if os.path.islink(full):
                continue
            try:
                resolve_path(full, cfg)
            except ToolError:
                continue
            files_scanned += 1
            if files_scanned > MAX_SEARCH_FILES:
                stopped_early = True
                break
            try:
                if os.path.getsize(full) > MAX_READ_BYTES:
                    continue
                with open(full, "rb") as handle:
                    raw = handle.read()
            except OSError:
                continue
            if looks_binary(raw):
                files_skipped_binary += 1
                continue
            for number, line in enumerate(raw.decode("utf-8", errors="replace").splitlines(), 1):
                if test(line):
                    hits.append({
                        "path": relative(full, cfg),
                        "absolute_path": full,
                        "line": number,
                        "text": line.strip()[:400],
                    })
                    if len(hits) >= max_results:
                        stopped_early = True
                        break

    return {
        "pattern": pattern,
        "regex": bool(regex),
        "case_sensitive": bool(case_sensitive),
        "path": relative(root, cfg),
        "hits": hits,
        "count": len(hits),
        "files_scanned": files_scanned,
        "files_skipped_binary": files_skipped_binary,
        "truncated": stopped_early,
        "note": ("there may be more matches: " + str(len(hits)) + " is this bridge's cap, or "
                 + str(files_scanned) + " files was its scanning cap; narrow the path or "
                 "use a file_glob") if stopped_early else "",
    }


def _matches_glob(filename: str, pattern) -> bool:
    patterns = pattern if isinstance(pattern, list) else [pattern]
    for item in patterns:
        item = str(item)
        if "*" in item or "?" in item or "[" in item:
            if fnmatch.fnmatch(filename, item):
                return True
        elif filename.endswith(item):
            return True
    return False


# ---------------------------------------------------------------------------
# Web: search backends and page fetching
# ---------------------------------------------------------------------------

def search_config(cfg: dict) -> dict:
    """The "search" block of the policy, with the defaults filled in."""
    raw = cfg.get("search") or {}
    if not isinstance(raw, dict):
        raw = {}
    try:
        max_results = int(raw.get("max_results") or 8)
    except (TypeError, ValueError):
        max_results = 8
    try:
        timeout = int(raw.get("timeout") or 20)
    except (TypeError, ValueError):
        timeout = 20
    provider = str(raw.get("provider") or "none").lower()
    if provider not in SEARCH_PROVIDERS:
        provider = "none"
    keys = raw.get("keys")
    if not isinstance(keys, dict):
        keys = {}
    return {
        "provider": provider,
        "searxng_url": str(raw.get("searxng_url") or "").rstrip("/"),
        "api_key": str(raw.get("api_key") or ""),
        "max_results": max(1, min(20, max_results)),
        "timeout": max(3, min(60, timeout)),
        "safe_search": raw.get("safe_search", 1),
        "language": str(raw.get("language") or "en"),
        # "<provider>_url" replaces that provider's endpoint, for a self-hosted
        # proxy or a test double. Empty means the provider's public address.
        "urls": {name: str(raw.get(name + "_url") or "").rstrip("/")
                 for name in ("tavily", "brave", "serper", "exa", "duckduckgo", "firecrawl")},
        "keys": {name: str(keys.get(name) or "")
                 for name in ("tavily", "brave", "serper", "exa", "firecrawl")},
    }


def provider_key(settings: dict, provider: str) -> str:
    """The key for one provider: its own entry, else the shared search.api_key."""
    return settings["keys"].get(provider) or settings["api_key"]



def _decompress(raw: bytes, encoding: str) -> bytes:
    """Best-effort decompression that tolerates a truncated stream."""
    encoding = (encoding or "").lower()
    try:
        if "gzip" in encoding:
            return zlib.decompressobj(16 + zlib.MAX_WBITS).decompress(raw)
        if "deflate" in encoding:
            return zlib.decompressobj().decompress(raw)
    except zlib.error:
        return raw
    return raw


class _CheckedRedirectHandler(urllib.request.HTTPRedirectHandler):
    """Redirects are revalidated hop by hop.

    Checking only the first URL is no check at all: a public page can
    redirect straight at the bridge's own network (cloud metadata, LAN
    services). When block_private is set, every hop must stay public,
    stay http/https, and never downgrade https to http. Credentials are
    dropped when a redirect crosses to another host.
    """

    def __init__(self, block_private: bool):
        super().__init__()
        self.block_private = block_private

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        parsed = urllib.parse.urlparse(newurl)
        if parsed.scheme.lower() not in ("http", "https"):
            raise ToolError("that page redirects to a non-http address, "
                            "which will not be followed")
        if req.full_url.lower().startswith("https://") \
                and parsed.scheme.lower() == "http":
            raise ToolError("that page redirects from https down to http, "
                            "which will not be followed")
        if self.block_private and is_private_address(parsed.hostname or ""):
            raise ToolError(_PRIVATE_ERROR)
        new_request = super().redirect_request(req, fp, code, msg, headers, newurl)
        if new_request is not None:
            old_host = urllib.parse.urlparse(req.full_url).hostname
            if (parsed.hostname or "").lower() != (old_host or "").lower():
                for header in ("Authorization", "X-Api-Key", "Api-Key"):
                    new_request.remove_header(header)
        return new_request


def http_request(url: str, method: str = "GET", headers=None, body=None,
                 timeout: int = 20, max_bytes: int = MAX_FETCH_BYTES,
                 block_private: bool = False) -> dict:
    """One HTTP call. Raises ToolError with a readable reason on failure."""
    if not isinstance(url, str) or "://" not in url:
        raise ToolError("that is not a URL: " + str(url))
    scheme = url.split("://", 1)[0].lower()
    if scheme not in ("http", "https"):
        raise ToolError("only http and https URLs can be fetched (not " + scheme + ")")

    data = body
    if isinstance(body, str):
        data = body.encode("utf-8")
    request = urllib.request.Request(url, data=data, method=method)
    request.add_header("User-Agent", USER_AGENT)
    request.add_header("Accept-Encoding", "gzip, deflate")
    request.add_header("Accept", "application/json, text/html;q=0.9, */*;q=0.5")
    for name, value in (headers or {}).items():
        request.add_header(name, value)

    opener = urllib.request.build_opener(_CheckedRedirectHandler(block_private))
    started = time.monotonic()
    try:
        with opener.open(request, timeout=timeout) as response:
            raw = response.read(max_bytes + 1)
            status = response.status
            final_url = response.url
            content_type = response.headers.get("Content-Type", "")
            encoding = response.headers.get("Content-Encoding", "")
    except urllib.error.HTTPError as exc:
        detail = ""
        try:
            detail = exc.read(400).decode("utf-8", errors="replace").strip()
        except Exception:  # noqa: BLE001 - the body is only a hint
            detail = ""
        raise ToolError("the server answered HTTP " + str(exc.code)
                        + (": " + detail if detail else ""))
    except urllib.error.URLError as exc:
        raise ToolError("could not reach " + url + ": " + str(exc.reason))
    except (TimeoutError, OSError) as exc:
        raise ToolError("the request to " + url + " failed: " + str(exc))

    truncated = len(raw) > max_bytes
    raw = _decompress(raw[:max_bytes], encoding)
    if truncated:
        raw = raw[:max_bytes]
    return {
        "status": status,
        "final_url": final_url,
        "content_type": content_type,
        "body": raw,
        "truncated": truncated,
        "took_ms": int((time.monotonic() - started) * 1000),
    }


def _http_json(url, method="GET", headers=None, payload=None, timeout=20) -> dict:
    body = json.dumps(payload) if payload is not None else None
    extra = dict(headers or {})
    if body is not None:
        extra["Content-Type"] = "application/json"
    result = http_request(url, method=method, headers=extra, body=body, timeout=timeout,
                          max_bytes=MAX_FETCH_BYTES)
    text = result["body"].decode("utf-8", errors="replace")
    try:
        parsed = json.loads(text)
    except (ValueError, UnicodeDecodeError):
        raise ToolError("the search backend did not answer with JSON (HTTP "
                        + str(result["status"]) + "): " + text[:200])
    if not isinstance(parsed, dict):
        raise ToolError("the search backend answered with an unexpected JSON shape")
    return parsed


def _clean(value, limit: int = 600) -> str:
    if value is None:
        return ""
    text = html.unescape(str(value))
    text = re.sub(r"<[^>]+>", " ", text)
    text = re.sub(r"\s+", " ", text).strip()
    return text[:limit]


def _result(title="", url="", snippet="", published="", score=None) -> dict:
    item = {"title": _clean(title, 300), "url": str(url or "").strip(),
            "snippet": _clean(snippet)}
    if published:
        item["published"] = _clean(published, 60)
    if score is not None:
        item["score"] = score
    return item


def _searxng(query, settings, limit):
    if not settings["searxng_url"]:
        raise ToolError("this bridge has no SearXNG address; set search.searxng_url "
                        "in its policy file (for example http://localhost:8888)")
    url = (settings["searxng_url"] + "/search?" + urllib.parse.urlencode({
        "q": query,
        "format": "json",
        "language": settings["language"],
        "safesearch": str(settings["safe_search"]),
    }))
    data = _http_json(url, timeout=settings["timeout"])
    results = [_result(item.get("title"), item.get("url"), item.get("content"),
                       item.get("publishedDate"), item.get("score"))
               for item in (data.get("results") or [])[:limit]]
    answers = [_clean(item.get("answer"), 800) for item in (data.get("answers") or [])]
    if not answers and data.get("infoboxes"):
        answers = [_clean((data["infoboxes"][0] or {}).get("content"), 800)]
    return {"results": results,
            "answer": " ".join([answer for answer in answers if answer])}


def _tavily(query, settings, limit):
    data = _http_json(settings["urls"]["tavily"] or "https://api.tavily.com/search", method="POST",
                      payload={
                          "api_key": provider_key(settings, "tavily"),
                          "query": query,
                          "max_results": limit,
                          "include_answer": True,
                          "search_depth": "basic",
                      },
                      timeout=settings["timeout"])
    results = [_result(item.get("title"), item.get("url"), item.get("content"),
                       None, item.get("score"))
               for item in (data.get("results") or [])[:limit]]
    return {"results": results, "answer": _clean(data.get("answer"), 1200)}


def _brave(query, settings, limit):
    url = (settings["urls"]["brave"] or "https://api.search.brave.com/res/v1/web/search") \
        + "?" + urllib.parse.urlencode({"q": query, "count": limit})
    data = _http_json(url, headers={"X-Subscription-Token": provider_key(settings, "brave"),
                                    "Accept": "application/json"},
                      timeout=settings["timeout"])
    web = data.get("web") or {}
    results = [_result(item.get("title"), item.get("url"), item.get("description"),
                       item.get("age"))
               for item in (web.get("results") or [])[:limit]]
    answer = ""
    for infobox in ((data.get("infobox") or {}).get("results") or []):
        answer = _clean(infobox.get("description"), 1200)
        if answer:
            break
    return {"results": results, "answer": answer}


def _serper(query, settings, limit):
    data = _http_json(settings["urls"]["serper"] or "https://google.serper.dev/search",
                      method="POST",
                      headers={"X-API-KEY": provider_key(settings, "serper")},
                      payload={"q": query, "num": limit},
                      timeout=settings["timeout"])
    results = [_result(item.get("title"), item.get("link"), item.get("snippet"),
                       item.get("date"))
               for item in (data.get("organic") or [])[:limit]]
    answer = ""
    box = data.get("answerBox") or {}
    if isinstance(box, dict):
        answer = _clean(box.get("answer") or box.get("snippet"), 1200)
    if not answer:
        answer = _clean((data.get("knowledgeGraph") or {}).get("description"), 1200)
    return {"results": results, "answer": answer}


def _exa(query, settings, limit):
    data = _http_json(settings["urls"]["exa"] or "https://api.exa.ai/search", method="POST",
                      headers={"x-api-key": provider_key(settings, "exa")},
                      payload={"query": query, "numResults": limit,
                               "contents": {"text": {"maxCharacters": 1200}}},
                      timeout=settings["timeout"])
    results = [_result(item.get("title"), item.get("url"), item.get("text"),
                       item.get("publishedDate"))
               for item in (data.get("results") or [])[:limit]]
    return {"results": results, "answer": ""}


class _DuckDuckGoParser(HTMLParser):
    """Pulls title/url/snippet out of DuckDuckGo's no-JavaScript HTML page.

    This is scraping, not an API: DuckDuckGo can change its markup at any time,
    which is why the bridge says so when it finds nothing rather than pretending
    the web is empty.
    """

    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.results = []
        self._current = None
        self._field = None
        self._field_tag = None

    def handle_starttag(self, tag, attrs):
        attributes = dict(attrs)
        classes = attributes.get("class", "") or ""
        if tag == "a" and ("result__a" in classes or "result-link" in classes):
            self._current = {"title": "", "url": attributes.get("href", ""), "snippet": ""}
            self._field = "title"
            self._field_tag = "a"
        elif self._current and ("result__snippet" in classes or "result-snippet" in classes):
            self._field = "snippet"
            self._field_tag = tag

    def handle_endtag(self, tag):
        if tag == self._field_tag:
            if self._field == "title" and self._current:
                self.results.append(self._current)
            self._field = None
            self._field_tag = None

    def handle_data(self, data):
        if self._field and self._current is not None:
            self._current[self._field] = self._current.get(self._field, "") + data


def _duckduckgo(query, settings, limit):
    bases = [settings["urls"]["duckduckgo"] or "https://html.duckduckgo.com/html/"]
    if not settings["urls"]["duckduckgo"]:
        bases.append("https://lite.duckduckgo.com/lite/")
    failure = "DuckDuckGo returned no readable search results; its page may have changed"
    parser = None
    for base in bases:
        url = base + "?" + urllib.parse.urlencode({"q": query})
        try:
            response = http_request(url, timeout=settings["timeout"])
        except ToolError as exc:
            failure = str(exc)
            continue
        text = response["body"].decode("utf-8", errors="replace")
        lower = text.lower()
        if any(marker in lower for marker in ("anomaly.js", "anomaly-modal", "anomaly-form", "challenge-form", "bots use duckduckgo")):
            failure = "DuckDuckGo asked for a bot check"
            continue
        parser = _DuckDuckGoParser()
        parser.feed(text)
        if parser.results or "no-results" in lower or "no results found" in lower:
            break
        parser = None
    if parser is None:
        raise ToolError(failure + "; try again or choose another backend in Web search settings")
    results = []
    for item in parser.results[:limit]:
        link = item.get("url", "")
        if link.startswith("//"):
            link = "https:" + link
        if "duckduckgo.com/l/" in link:
            target = urllib.parse.parse_qs(urllib.parse.urlparse(link).query).get("uddg")
            if target:
                link = target[0]
        results.append(_result(item.get("title"), link, item.get("snippet")))
    outcome = {"results": results, "answer": ""}
    if not results:
        outcome["note"] = "DuckDuckGo returned no results for this query; try different words"
    return outcome


def _firecrawl_search(query, settings, limit):
    """Firecrawl's search. It answers with either a list (older) or a "web" key."""
    data = _http_json(settings["urls"]["firecrawl"] or "https://api.firecrawl.dev/v2/search",
                      method="POST",
                      headers={"Authorization": "Bearer " + provider_key(settings, "firecrawl")},
                      payload={"query": query, "limit": limit},
                      timeout=settings["timeout"])
    if data.get("success") is False:
        raise ToolError("Firecrawl refused the search: "
                        + str(data.get("error") or data.get("message") or "no reason given"))
    payload = data.get("data")
    items = []
    if isinstance(payload, list):
        items = payload
    elif isinstance(payload, dict):
        items = (payload.get("web") or payload.get("news") or [])
    results = [_result(item.get("title"), item.get("url"),
                       item.get("description") or item.get("markdown") or item.get("content"))
               for item in items[:limit]]
    return {"results": results, "answer": _clean(data.get("answer"), 1200)}


def web_search(cfg: dict, query, max_results=None, provider=None, api_key=None) -> dict:
    """Search the web through whichever backend was asked for.

    The provider and the key may both come with the request: KOReader's plugin
    keeps the reader's search key on the reader, so the machine never has to store
    it. A key sent this way overrides the policy file for this one call only, and
    it is never written to the audit log.
    """
    if not isinstance(query, str) or not query.strip():
        raise ToolError("no search query was given")
    if not cfg.get("allow_fetch", True):
        raise ToolError("this bridge has web access switched off (allow_fetch is false)")

    settings = search_config(cfg)
    selected = str(provider or settings["provider"]).lower()
    if selected not in SEARCH_PROVIDERS:
        raise ToolError("unknown search provider: " + selected)
    if selected == "none":
        raise ToolError("no search provider was chosen: set one in KOShell's Web search "
                        "settings on the reader, or search.provider in this bridge's "
                        "policy file ("
                        + ", ".join(name for name in SEARCH_PROVIDERS if name != "none")
                        + ")")

    if api_key:
        # For this call only: the reader's key wins over anything stored here.
        settings["api_key"] = str(api_key)
        settings["keys"][selected] = str(api_key)

    try:
        limit = max(1, min(20, int(max_results))) if max_results else settings["max_results"]
    except (TypeError, ValueError):
        limit = settings["max_results"]

    needs_key = {"tavily": "Tavily", "brave": "Brave", "serper": "Serper", "exa": "Exa",
                 "firecrawl": "Firecrawl"}
    if selected in needs_key and not provider_key(settings, selected):
        raise ToolError("there is no API key for " + needs_key[selected]
                        + ": type one in KOShell's Web search settings on the reader, "
                        "or set search.api_key in this bridge's policy file")

    backends = {"searxng": _searxng, "tavily": _tavily, "brave": _brave,
                "serper": _serper, "exa": _exa, "firecrawl": _firecrawl_search,
                "duckduckgo": _duckduckgo}
    started = time.monotonic()
    outcome = backends[selected](query, settings, limit)
    results = outcome.get("results") or []
    payload = {
        "provider": selected,
        "query": query,
        "results": results,
        "count": len(results),
        "answer": outcome.get("answer") or "",
        "took_ms": int((time.monotonic() - started) * 1000),
    }
    if outcome.get("note"):
        payload["note"] = outcome["note"]
    elif not results and not payload["answer"]:
        payload["note"] = ("the provider returned nothing for this query; try different "
                           "words, or check the bridge's search settings")
    return payload


# ---------------------------------------------------------------------------
# Web: reading a page
# ---------------------------------------------------------------------------

class _TextExtractor(HTMLParser):
    """Turns one HTML page into readable text, keeping the title and links."""

    SKIP = {"script", "style", "noscript", "template", "svg", "canvas", "iframe"}
    BLOCK = {"p", "div", "br", "li", "tr", "td", "th", "h1", "h2", "h3", "h4", "h5",
             "h6", "section", "article", "header", "footer", "blockquote", "pre",
             "table", "ul", "ol", "nav", "aside", "form", "hr", "main", "figure"}

    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.parts = []
        self.links = []
        self.title = ""
        self._skipping = 0
        self._in_title = False

    def handle_starttag(self, tag, attrs):
        if tag in self.SKIP:
            self._skipping += 1
            return
        if tag == "title":
            self._in_title = True
        if tag == "a":
            href = dict(attrs).get("href", "")
            if href.startswith("http") and len(self.links) < 50:
                self.links.append(href)
        if tag in self.BLOCK and self.parts:
            self.parts.append("\n")

    def handle_endtag(self, tag):
        if tag in self.SKIP and self._skipping:
            self._skipping -= 1
            return
        if tag == "title":
            self._in_title = False
        if tag in self.BLOCK and self.parts:
            self.parts.append("\n")

    def handle_data(self, data):
        if self._in_title:
            self.title += data
        if self._skipping:
            return
        self.parts.append(data)

    def text(self, max_chars: int):
        raw = "".join(self.parts)
        lines = []
        for line in raw.splitlines():
            collapsed = re.sub(r"[ \t\r\f\v]+", " ", line).strip()
            if collapsed:
                lines.append(collapsed)
        text = "\n".join(lines)
        return text[:max_chars], len(text) > max_chars


_PRIVATE_ERROR = ("that address is on the bridge's own network; reading it is off "
                  "(fetch_allow_private is false in its policy)")


def is_private_address(host: str) -> bool:
    if not host:
        return True
    if host.lower() in ("localhost", "localhost.localdomain"):
        return True
    try:
        infos = socket.getaddrinfo(host, None)
    except OSError:
        return False
    for info in infos:
        try:
            parsed = ipaddress.ip_address(info[4][0])
        except ValueError:
            continue
        if (parsed.is_private or parsed.is_loopback or parsed.is_link_local
                or parsed.is_reserved or parsed.is_multicast or parsed.is_unspecified):
            return True
    return False


def fetch_url(cfg: dict, url, max_chars=None, max_bytes=None) -> dict:
    """Fetch one page and return it as readable text.

    HTML is reduced to text with its title and links; JSON and plain text come
    back as they are. Private addresses are refused unless the policy opts in,
    so a link the model was asked to read cannot quietly become a look at the
    bridge's own services.
    """
    if not cfg.get("allow_fetch", True):
        raise ToolError("this bridge has web access switched off (allow_fetch is false)")
    if not isinstance(url, str) or "://" not in url:
        raise ToolError("no URL was given")
    parsed = urllib.parse.urlparse(url.strip())
    if parsed.scheme.lower() not in ("http", "https"):
        raise ToolError("only http and https links can be read")
    if not cfg.get("fetch_allow_private", False) and is_private_address(parsed.hostname or ""):
        raise ToolError(_PRIVATE_ERROR)

    try:
        limit_chars = min(int(max_chars), MAX_FETCH_CHARS) if max_chars else MAX_FETCH_CHARS
    except (TypeError, ValueError):
        limit_chars = MAX_FETCH_CHARS
    try:
        limit_bytes = min(int(max_bytes), MAX_FETCH_BYTES) if max_bytes else int(
            cfg.get("fetch_max_bytes", MAX_FETCH_BYTES))
    except (TypeError, ValueError):
        limit_bytes = MAX_FETCH_BYTES

    response = http_request(url.strip(), timeout=int(cfg.get("fetch_timeout", FETCH_TIMEOUT)),
                            max_bytes=max(1024, limit_bytes),
                            block_private=not cfg.get("fetch_allow_private", False))
    content_type = (response["content_type"] or "").split(";")[0].strip().lower()
    raw = response["body"]
    payload = {
        "url": url.strip(),
        "final_url": response["final_url"],
        "status": response["status"],
        "content_type": content_type or "unknown",
        "bytes": len(raw),
        "truncated": response["truncated"],
        "took_ms": response["took_ms"],
    }

    looks_html = content_type in ("text/html", "application/xhtml+xml") \
        or raw.lstrip()[:1] == b"<"
    if looks_html:
        extractor = _TextExtractor()
        extractor.feed(raw.decode("utf-8", errors="replace"))
        text, cut = extractor.text(limit_chars)
        payload.update({
            "title": _clean(extractor.title, 300),
            "text": text,
            "chars": len(text),
            "links": extractor.links[:25],
            "format": "text extracted from HTML",
            "truncated": payload["truncated"] or cut,
        })
    else:
        decoded = raw.decode("utf-8", errors="replace")
        if "json" in content_type:
            try:
                decoded = json.dumps(json.loads(decoded), indent=2, ensure_ascii=False)
            except ValueError:
                pass
        payload.update({"title": "", "text": decoded[:limit_chars], "chars": len(decoded),
                        "links": [],
                        "format": content_type or "bytes decoded as UTF-8"})
        payload["truncated"] = payload["truncated"] or len(decoded) > limit_chars

    if payload["truncated"]:
        payload["note"] = ("this page was cut at " + str(payload["chars"])
                           + " characters or " + str(payload["bytes"])
                           + " bytes; ask for a part of it, or use a command such as "
                           "curl with head if you need more")
    return payload

# ---------------------------------------------------------------------------
# Checkpoints: undo for what the agent changed
# ---------------------------------------------------------------------------

class Checkpoints:
    """Keeps the previous content of every file the agent changes.

    This is the "restore checkpoint" idea from Cline and Cursor, kept on the
    bridge because that is where the files are. Restoring changes files only; it
    never touches the conversation, so it is safe to do at any point.
    """

    def __init__(self, directory, max_entries: int = 500, max_file_bytes: int = 8 * 1024 * 1024):
        self.directory = os.path.expanduser(str(directory or ""))
        self.index_path = os.path.join(self.directory, "index.jsonl")
        self.max_entries = max(10, int(max_entries))
        self.max_file_bytes = max(1024, int(max_file_bytes))
        self._lock = threading.RLock()

    @property
    def enabled(self) -> bool:
        return bool(self.directory)

    def _read_index(self) -> list:
        if not self.directory or not os.path.exists(self.index_path):
            return []
        entries = []
        try:
            with open(self.index_path, "r", encoding="utf-8") as handle:
                for line in handle:
                    line = line.strip()
                    if not line:
                        continue
                    try:
                        entries.append(json.loads(line))
                    except ValueError:
                        continue
        except OSError:
            return []
        return entries

    def _write_index(self, entries: list) -> None:
        temporary = self.index_path + ".tmp"
        with open(temporary, "w", encoding="utf-8") as handle:
            for entry in entries:
                handle.write(json.dumps(entry, ensure_ascii=False) + "\n")
        os.replace(temporary, self.index_path)

    def _trim(self, entries: list) -> list:
        if len(entries) <= self.max_entries:
            return entries
        dropped = entries[:len(entries) - self.max_entries]
        for entry in dropped:
            content_file = entry.get("content_file")
            if content_file and os.path.exists(content_file):
                try:
                    os.remove(content_file)
                except OSError:
                    pass
        return entries[-self.max_entries:]

    def record(self, path: str, session: str, tool: str) -> dict:
        """Snapshot one file before a tool changes it. Called by the tools."""
        if not self.enabled:
            return {"recorded": False, "note": "checkpoints are switched off on this bridge"}
        with self._lock:
            os.makedirs(self.directory, mode=0o700, exist_ok=True)
            entries = self._read_index()
            sequence = (entries[-1]["seq"] + 1) if entries else 1
            entry_id = uuid.uuid4().hex
            existed = os.path.isfile(path)
            size = os.path.getsize(path) if existed else 0
            content_file = ""
            restorable = True
            note = ""
            if os.path.isdir(path):
                # A whole tree is not snapshotted; say so instead of recording a
                # state that would restore as "this directory never existed".
                restorable = False
                note = ("this is a directory: its contents are not snapshotted, so a "
                        "deletion of it cannot be undone by a checkpoint")
            elif existed and size <= self.max_file_bytes:
                content_file = os.path.join(self.directory, entry_id + ".bin")
                try:
                    with open(path, "rb") as source, open(content_file, "wb") as target:
                        while True:
                            chunk = source.read(1024 * 256)
                            if not chunk:
                                break
                            target.write(chunk)
                except OSError as exc:
                    restorable = False
                    note = "the previous content could not be copied: " + str(exc)
                    content_file = ""
            elif existed:
                restorable = False
                note = ("this file was larger than the bridge snapshots ("
                        + str(self.max_file_bytes) + " bytes), so it cannot be restored")
            entry = {
                "id": entry_id, "seq": sequence, "time": time.time(),
                "session": session or "", "tool": tool, "path": path,
                "existed": existed, "size": size, "content_file": content_file,
                "restorable": restorable,
            }
            if note:
                entry["note"] = note
            entries.append(entry)
            self._write_index(self._trim(entries))
            outcome = {"recorded": True, "id": entry_id}
            if note:
                outcome["note"] = note
            return outcome

    def edit(self, cfg, **args):
        with self._lock:
            def checkpoint(path, tool):
                return self.record(path, "", tool)

            result = edit_file(cfg, checkpoint=checkpoint, **args)
            saved = result.get("checkpoint", {})
            if saved.get("recorded") and not saved.get("note"):
                result["undo_id"] = saved["id"]
            return result

    def undo_edit(self, cfg, undo_id, expected_revision=None):
        if not isinstance(undo_id, str) or not re.fullmatch(r"[0-9a-f]{32}", undo_id):
            raise ToolError("invalid edit reference")
        with self._lock:
            entries = self._read_index()
            entry = next((item for item in entries if item["id"] == undo_id), None)
            if not entry or entry["tool"] != "edit_file" or not entry["restorable"]:
                raise ToolError("this edit is no longer available to undo")
            target = resolve_path(entry["path"], cfg, for_write=True)
            if target != entry["path"] or not os.path.isfile(target):
                raise ToolError("the edited file has moved or is no longer available")
            with open(target, "rb") as handle:
                current = handle.read(self.max_file_bytes + 1)
            if len(current) > self.max_file_bytes:
                raise ToolError("the file is now too large to review")
            original = Path(self.directory, undo_id + ".bin").read_bytes()
            revision = file_revision(target, current)
            if expected_revision is None:
                try:
                    changes = diff_for(relative(target, cfg), current.decode(), original.decode())
                except UnicodeDecodeError:
                    raise ToolError("the file is no longer UTF-8 text")
                return dict(changes, revision=revision, path=relative(target, cfg))
            if expected_revision != revision:
                raise ToolError("the file changed again; review undo again")
            replace_text_file(target, original, revision)
            self._write_index([item for item in entries if item is not entry])
            Path(self.directory, undo_id + ".bin").unlink(missing_ok=True)
            return {"restored": True, "path": relative(target, cfg)}

    def list_entries(self, session=None, limit: int = 50) -> list:
        entries = self._read_index()
        if session:
            entries = [entry for entry in entries if entry.get("session") == session]
        try:
            limit = max(1, min(500, int(limit)))
        except (TypeError, ValueError):
            limit = 50
        return entries[-limit:]

    def sessions(self) -> list:
        seen = {}
        for entry in self._read_index():
            name = entry.get("session") or ""
            summary = seen.setdefault(name, {"session": name, "files": set(), "entries": 0,
                                             "first_time": entry.get("time"),
                                             "last_time": entry.get("time")})
            summary["entries"] += 1
            summary["files"].add(entry.get("path"))
            summary["last_time"] = entry.get("time")
        return [{"session": item["session"], "entries": item["entries"],
                 "files": len(item["files"]), "first_time": item["first_time"],
                 "last_time": item["last_time"]} for item in seen.values()]

    def restore(self, session=None, until_id=None) -> dict:
        """Put files back the way they were.

        Without an id this undoes the whole session: for each file it touched,
        the state recorded the first time it was touched is put back. With an
        id, everything changed *after* that checkpoint is undone, and the undone
        checkpoints are forgotten so the timeline stays truthful.
        """
        entries = self._read_index()
        if not entries:
            return {"restored": 0, "files": [], "note": "there are no checkpoints to restore"}
        target = None
        if until_id:
            for entry in entries:
                if entry.get("id") == str(until_id):
                    target = entry
                    break
            if target is None:
                raise ToolError("there is no checkpoint with id " + str(until_id))
        candidates = [entry for entry in entries
                      if (not session or entry.get("session") == session)
                      and (target is None or entry.get("seq", 0) > target.get("seq", 0))]
        if not candidates:
            return {"restored": 0, "files": [],
                    "note": "nothing was changed after that point"}

        first_per_path = {}
        for entry in candidates:  # the list is in order, so the first one wins
            first_per_path.setdefault(entry["path"], entry)

        restored = []
        problems = []
        for path, entry in first_per_path.items():
            if not entry.get("restorable"):
                problems.append(path + ": " + entry.get("note", "not restorable"))
                continue
            try:
                if entry.get("existed"):
                    with open(entry["content_file"], "rb") as source:
                        with open(path, "wb") as destination:
                            while True:
                                chunk = source.read(1024 * 256)
                                if not chunk:
                                    break
                                destination.write(chunk)
                elif os.path.exists(path):
                    os.remove(path)
                restored.append(path)
            except OSError as exc:
                problems.append(path + ": " + str(exc))

        keep = [entry for entry in entries if entry not in candidates]
        with self._lock:
            for entry in candidates:
                content_file = entry.get("content_file")
                if content_file and os.path.exists(content_file):
                    try:
                        os.remove(content_file)
                    except OSError:
                        pass
            self._write_index(keep)

        result = {"restored": len(restored), "files": restored,
                  "checkpoint": target["id"] if target else "the start of the session"}
        if problems:
            result["problems"] = problems
        return result



def unified_diff(before: str, after: str, path: str, context: int = 3,
                 max_lines: int = 300) -> tuple:
    """A unified diff of one file, sized for an e-reader screen.

    Returns (text, truncated). The diff is the honest record of what an edit
    did, which is what makes "approve this edit" a real decision rather than a
    promise.
    """
    import difflib
    diff = difflib.unified_diff(before.splitlines(keepends=True), after.splitlines(keepends=True),
                                fromfile="a/" + path, tofile="b/" + path, n=context)
    lines = []
    for line in diff:
        if len(lines) >= max_lines:
            lines.append("... the diff was cut at " + str(max_lines) + " lines ...")
            return "\n".join(lines), True
        if line.endswith("\r\n"):
            lines.append(line[:-2] + r"\r")
        elif line.endswith("\n"):
            lines.append(line[:-1])
        else:
            lines.append(line + "\n\\ No newline at end of file")
    return "\n".join(lines), False


def diff_for(path: str, before: str, after: str, limit: int = 300) -> dict:
    if before == after:
        return {"diff": "", "diff_truncated": False}
    text, truncated = unified_diff(before, after, path, max_lines=limit)
    if len(text) > 16000:
        text = text[:16000] + "\n… [preview truncated]"
        truncated = True
    return {"diff": text, "diff_truncated": truncated}
