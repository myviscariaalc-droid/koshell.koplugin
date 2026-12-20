#!/usr/bin/env python3
"""Tests for the KOShell bridge's file and web capabilities (agent_tools.py).

These call the functions directly with a temporary directory as the bridge's
working area, and start small local HTTP servers to stand in for a SearXNG
instance and for a web page.

    python3 -m unittest discover -s tests -v
"""

from __future__ import annotations

import importlib.util
import json
import os
import sys
import tempfile
import threading
import unittest.mock
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

BRIDGE_DIR = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(BRIDGE_DIR))

_spec = importlib.util.spec_from_file_location("agent_tools", BRIDGE_DIR / "agent_tools.py")
tools = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(tools)


def bridge_config(directory, **overrides):
    cfg = {
        "cwd": directory,
        "allowed_dirs": [directory],
        "deny": [],
        "allow_writes": True,
        "allow_remove": False,
        "allow_fetch": True,
        "fetch_allow_private": False,
        "max_read_bytes": tools.MAX_READ_BYTES,
        "fetch_max_bytes": tools.MAX_FETCH_BYTES,
        "fetch_timeout": tools.FETCH_TIMEOUT,
        "search": {"provider": "none"},
    }
    cfg.update(overrides)
    return cfg


def write(directory, name, content, binary=False):
    path = Path(directory) / name
    path.parent.mkdir(parents=True, exist_ok=True)
    if binary:
        path.write_bytes(content)
    else:
        path.write_text(content, encoding="utf-8")
    return path


class ToolTestCase(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.dir = self._tmp.name
        self.cfg = bridge_config(self.dir)

    def tearDown(self):
        self._tmp.cleanup()

    def refusal(self, function, *args, **kwargs):
        with self.assertRaises(tools.ToolError) as caught:
            function(self.cfg, *args, **kwargs)
        return str(caught.exception)


class WorkspaceTests(ToolTestCase):
    """Browsing for a working directory, and choosing one."""

    def test_the_listing_is_directories_only(self):
        (Path(self.dir) / "site").mkdir()
        (Path(self.dir) / "site" / "css").mkdir()
        (Path(self.dir) / "notes.txt").write_text("x", encoding="utf-8")
        listing = tools.list_dirs(self.cfg)
        self.assertEqual([entry["name"] for entry in listing["dirs"]], ["site"])
        self.assertEqual(listing["dirs"][0]["path"],
                         os.path.join(os.path.realpath(self.dir), "site"))
        self.assertEqual(listing["dirs"][0]["relative"], "site")

    def test_browsing_a_file_is_refused(self):
        write(self.dir, "notes.txt", "x")
        self.assertIn("not a directory", self.refusal(tools.list_dirs, "notes.txt"))

    def test_choosing_a_directory_changes_the_working_directory_and_nothing_else(self):
        (Path(self.dir) / "project").mkdir()
        result = tools.set_workspace(self.cfg, "project")
        self.assertEqual(result["cwd"], os.path.join(os.path.realpath(self.dir), "project"))
        self.assertEqual(self.cfg["cwd"], result["cwd"])
        self.assertEqual(self.cfg["allowed_dirs"], [self.dir],
                         "choosing a folder never widens the limits")

    def test_choosing_outside_the_limits_is_refused_and_changes_nothing(self):
        outside = tempfile.mkdtemp()
        try:
            self.assertIn("outside the directories",
                          self.refusal(tools.set_workspace, outside))
            self.assertEqual(self.cfg["cwd"], self.dir, "nothing changed")
        finally:
            os.rmdir(outside)


class RootAllowedTests(ToolTestCase):
    def test_the_filesystem_root_as_an_allowed_dir_covers_everything(self):
        self.cfg["allowed_dirs"] = ["/"]
        book = os.path.realpath(os.path.join(self.dir, "book.epub"))
        self.assertTrue(tools.is_inside(book, "/"))
        self.assertTrue(tools.is_inside("/", "/"))
        self.assertEqual(tools.resolve_path(book, self.cfg), book)
        self.assertEqual(tools.relative(book, self.cfg), book.lstrip("/"))
        self.assertEqual(tools.relative("/", self.cfg), ".")

    def test_a_non_root_allowed_dir_still_covers_only_itself(self):
        self.assertFalse(tools.is_inside("/home/pi", self.dir))
        self.assertTrue(tools.is_inside(os.path.realpath(self.dir) + "/x.txt", self.dir))


class DownloadTests(ToolTestCase):
    """describe_file: what may be sent from this machine to the e-reader."""

    def test_describes_a_file_ready_to_send(self):
        write(self.dir, "book.epub", b"not really a book", binary=True)
        info = tools.describe_file(self.cfg, "book.epub")
        self.assertEqual(info["name"], "book.epub")
        self.assertEqual(info["size"], 17)
        self.assertEqual(info["absolute_path"],
                         os.path.join(os.path.realpath(self.dir), "book.epub"))
        self.assertEqual(info["max_download_bytes"], tools.MAX_DOWNLOAD_BYTES)

    def test_a_directory_and_a_missing_file_are_refused(self):
        (Path(self.dir) / "site").mkdir()
        self.assertIn("folder", self.refusal(tools.describe_file, "site"))
        self.assertIn("no file", self.refusal(tools.describe_file, "gone.txt"))

    def test_paths_outside_the_limits_and_denied_paths_are_refused(self):
        write(self.dir, "kept.txt", "x")
        self.assertIn("outside the directories",
                      self.refusal(tools.describe_file, "/etc/passwd"))
        self.cfg["deny"] = [r"secrets"]
        self.assertIn("deny rule", self.refusal(tools.describe_file, "secrets.txt"))

    def test_a_file_over_the_limit_is_refused_before_it_starts(self):
        write(self.dir, "big.bin", b"x" * 2048, binary=True)
        self.cfg["max_download_bytes"] = 1024
        self.assertIn("max_download_bytes", self.refusal(tools.describe_file, "big.bin"))


class PathTests(ToolTestCase):
    def test_relative_paths_are_resolved_against_the_working_directory(self):
        self.assertEqual(tools.resolve_path("notes.txt", self.cfg),
                         os.path.join(os.path.realpath(self.dir), "notes.txt"))

    def test_paths_outside_the_working_area_are_refused(self):
        self.assertIn("outside the directories",
                      self.refusal(lambda cfg: tools.resolve_path("/etc/passwd", cfg)))
        self.assertIn("outside the directories",
                      self.refusal(lambda cfg: tools.resolve_path(
                          os.path.join(self.dir, ".."), cfg)))

    def test_a_symlink_cannot_escape_the_working_area(self):
        write(self.dir, "inside.txt", "fine")
        os.symlink("/etc", os.path.join(self.dir, "escape"))
        self.assertIn("outside the directories", self.refusal(tools.read_file, "escape/hostname"))

    def test_deny_rules_apply_to_paths(self):
        self.cfg["deny"] = [r"\.ssh/", r"secrets"]
        self.assertIn("deny rule", self.refusal(tools.read_file, self.dir + "/x/.ssh/id_rsa"))
        self.assertIn("deny rule", self.refusal(tools.read_file, "secrets/keys.txt"))

    def test_empty_and_nul_paths_are_refused(self):
        self.assertIn("no path", self.refusal(lambda cfg: tools.resolve_path("", cfg)))
        self.assertIn("NUL", self.refusal(lambda cfg: tools.resolve_path("a\x00b", cfg)))

    def test_writes_can_be_switched_off_bridge_wide(self):
        self.cfg["allow_writes"] = False
        self.assertIn("read-only", self.refusal(tools.write_file, "a.txt", "hello"))
        self.assertIn("read-only", self.refusal(tools.make_directory, "new"))
        write(self.dir, "a.txt", "hello")
        self.assertEqual(tools.read_file(self.cfg, "a.txt")["content"], "hello")


class ListTests(ToolTestCase):
    def test_a_listing_shows_files_and_directories(self):
        write(self.dir, "keep.txt", "x")
        write(self.dir, "sub/deep.txt", "y")
        os.mkdir(os.path.join(self.dir, "empty"))
        result = tools.list_directory(self.cfg, ".")
        names = sorted(entry["name"] for entry in result["entries"])
        self.assertEqual(names, ["empty", "keep.txt", "sub"])
        types = {entry["name"]: entry["type"] for entry in result["entries"]}
        self.assertEqual(types["sub"], "dir")
        self.assertEqual(types["keep.txt"], "file")
        self.assertEqual(result["count"], 3)

    def test_recursion_and_depth_are_respected(self):
        write(self.dir, "a/b/c/d.txt", "deep")
        shallow = tools.list_directory(self.cfg, ".", recursive=True, depth=1)
        self.assertNotIn("d.txt", [entry["name"] for entry in shallow["entries"]])
        deep = tools.list_directory(self.cfg, ".", recursive=True, depth=4)
        self.assertIn("d.txt", [entry["name"] for entry in deep["entries"]])

    def test_noise_directories_and_hidden_files_are_skipped(self):
        write(self.dir, "node_modules/pkg/index.js", "x")
        write(self.dir, ".git/config", "x")
        write(self.dir, ".hidden", "x")
        names = [entry["name"] for entry in
                 tools.list_directory(self.cfg, ".", recursive=True)["entries"]]
        self.assertNotIn("node_modules", names)
        self.assertNotIn(".git", names)
        self.assertNotIn(".hidden", names)
        hidden = tools.list_directory(self.cfg, ".", show_hidden=True)["entries"]
        self.assertIn(".hidden", [entry["name"] for entry in hidden])

    def test_denied_and_escaping_entries_are_not_listed_or_searched(self):
        write(self.dir, "private-notes/secret.txt", "needle")
        write(self.dir, "open.txt", "needle")
        outside = tempfile.mkdtemp()
        try:
            write(outside, "escaped.txt", "needle")
            os.symlink(outside, os.path.join(self.dir, "escape"))
            self.cfg["deny"] = ["private-notes"]
            names = [entry["name"] for entry in
                     tools.list_directory(self.cfg, ".", recursive=True)["entries"]]
            self.assertNotIn("private-notes", names)
            self.assertNotIn("secret.txt", names)
            self.assertNotIn("escape", names)
            self.assertNotIn("escaped.txt", names)
            hits = tools.search_files(self.cfg, "needle")["hits"]
            self.assertEqual([hit["path"] for hit in hits], ["open.txt"])
        finally:
            os.remove(os.path.join(outside, "escaped.txt"))
            os.rmdir(outside)

    def test_listing_a_file_is_refused(self):
        write(self.dir, "a.txt", "x")
        self.assertIn("not a directory", self.refusal(tools.list_directory, "a.txt"))


class ReadTests(ToolTestCase):
    def test_a_text_file_is_read(self):
        write(self.dir, "notes.txt", "one\ntwo\n")
        result = tools.read_file(self.cfg, "notes.txt")
        self.assertEqual(result["content"], "one\ntwo\n")
        self.assertEqual(result["lines"], 2)
        self.assertEqual(result["size"], 8)
        self.assertFalse(result["truncated"])
        self.assertFalse(result["binary"])

    def test_long_files_come_back_in_parts_and_say_so(self):
        self.cfg["max_read_bytes"] = 1024
        write(self.dir, "big.txt", "x" * 5000)
        first = tools.read_file(self.cfg, "big.txt")
        self.assertTrue(first["truncated"])
        self.assertEqual(len(first["content"]), 1024)
        self.assertIn("read again with offset=1024", first["note"])
        second = tools.read_file(self.cfg, "big.txt", offset=first["next_offset"])
        self.assertEqual(second["offset"], 1024)
        self.assertEqual(len(second["content"]), 1024)

    def test_a_binary_file_is_described_not_dumped(self):
        write(self.dir, "blob.bin", b"\x00\x01\x02\xff" * 100, binary=True)
        result = tools.read_file(self.cfg, "blob.bin")
        self.assertTrue(result["binary"])
        self.assertEqual(result["content"], "")
        self.assertIn("binary", result["note"])

    def test_missing_files_and_directories_are_refused(self):
        self.assertIn("no file", self.refusal(tools.read_file, "ghost.txt"))
        os.mkdir(os.path.join(self.dir, "folder"))
        self.assertIn("is a directory", self.refusal(tools.read_file, "folder"))


class WriteTests(ToolTestCase):
    def test_missing_or_invalid_content_preserves_the_existing_file(self):
        write(self.dir, "kept.txt", "keep this text")
        for content in (None, 17, False, [], {}):
            with self.subTest(content=content):
                self.assertIn("content", self.refusal(tools.write_file, "kept.txt", content))
                self.assertEqual((Path(self.dir) / "kept.txt").read_text(), "keep this text")
        self.assertIn("mode", self.refusal(tools.write_file, "kept.txt", "new", 17))
        self.assertEqual((Path(self.dir) / "kept.txt").read_text(), "keep this text")
        result = tools.write_file(self.cfg, "kept.txt", "")
        self.assertEqual(result["bytes_written"], 0)
        self.assertEqual((Path(self.dir) / "kept.txt").read_text(), "")

    def test_a_new_file_is_created_with_its_directories(self):
        result = tools.write_file(self.cfg, "plugin/main.lua", "return {}\n", mode="create")
        self.assertTrue(result["created"])
        self.assertEqual(result["lines"], 1)
        self.assertEqual(Path(self.dir, "plugin/main.lua").read_text(encoding="utf-8"),
                         "return {}\n")

    def test_overwrite_and_append(self):
        tools.write_file(self.cfg, "a.txt", "one")
        tools.write_file(self.cfg, "a.txt", "two")
        self.assertEqual(Path(self.dir, "a.txt").read_text(encoding="utf-8"), "two")
        tools.write_file(self.cfg, "a.txt", "three", mode="append")
        self.assertEqual(Path(self.dir, "a.txt").read_text(encoding="utf-8"), "twothree")

    def test_create_refuses_to_clobber_an_existing_file(self):
        tools.write_file(self.cfg, "a.txt", "keep me")
        self.assertIn("already exists", self.refusal(tools.write_file, "a.txt", "gone", "create"))
        self.assertEqual(Path(self.dir, "a.txt").read_text(encoding="utf-8"), "keep me")

    def test_bad_modes_are_refused(self):
        self.assertIn("mode must be", self.refusal(tools.write_file, "a.txt", "x", "squash"))

    def test_directories_can_be_made(self):
        self.assertTrue(tools.make_directory(self.cfg, "a/b/c")["created"])
        self.assertFalse(tools.make_directory(self.cfg, "a/b/c")["created"])


class EditTests(ToolTestCase):
    def test_missing_or_invalid_replacement_preserves_the_existing_file(self):
        write(self.dir, "kept.txt", "keep this text")
        for replacement in (None, 17, False, [], {}):
            with self.subTest(replacement=replacement):
                self.assertIn("replacement", self.refusal(tools.edit_file, "kept.txt", "this ", replacement))
                self.assertEqual((Path(self.dir) / "kept.txt").read_text(), "keep this text")
        tools.edit_file(self.cfg, "kept.txt", "this ", "")
        self.assertEqual((Path(self.dir) / "kept.txt").read_text(), "keep text")

    def setUp(self):
        super().setUp()
        write(self.dir, "code.lua", "local a = 1\nlocal b = 2\nprint(a + b)\n")

    def test_one_exact_replacement(self):
        result = tools.edit_file(self.cfg, "code.lua", "local a = 1", "local a = 10")
        self.assertEqual(result["replacements"], 1)
        self.assertIn("local a = 10", Path(self.dir, "code.lua").read_text(encoding="utf-8"))

    def test_missing_text_is_refused_with_advice(self):
        message = self.refusal(tools.edit_file, "code.lua", "local c = 3", "x")
        self.assertIn("does not appear", message)
        self.assertIn("read the file", message)

    def test_ambiguous_text_is_refused_unless_all_is_asked_for(self):
        write(self.dir, "twice.txt", "x = 1\nx = 1\n")
        self.assertIn("appears 2 times", self.refusal(tools.edit_file, "twice.txt", "x = 1", "y"))
        result = tools.edit_file(self.cfg, "twice.txt", "x = 1", "y", replace_all=True)
        self.assertEqual(result["replacements"], 2)

    def test_a_binary_file_is_not_edited(self):
        write(self.dir, "blob.bin", b"\x00\x01binary" * 50, binary=True)
        self.assertIn("binary", self.refusal(tools.edit_file, "blob.bin", "binary", "text"))

    def test_editing_a_missing_file_is_refused(self):
        self.assertIn("no file", self.refusal(tools.edit_file, "ghost.lua", "a", "b"))


class SearchTests(ToolTestCase):
    def setUp(self):
        super().setUp()
        write(self.dir, "src/one.lua", "local function hello()\n  return 'hi'\nend\n")
        write(self.dir, "src/two.txt", "Hello there\nnothing here\n")
        write(self.dir, "src/three.md", "# Hi\n")
        write(self.dir, "data.bin", b"\x00hello\x00", binary=True)

    def test_a_plain_search_is_literal_and_case_insensitive(self):
        result = tools.search_files(self.cfg, "hello")
        self.assertEqual(result["count"], 2)
        self.assertEqual(sorted(hit["path"] for hit in result["hits"]),
                         ["src/one.lua", "src/two.txt"])
        self.assertEqual(result["hits"][0]["line"], 1)

    def test_metacharacters_are_not_treated_as_a_pattern(self):
        write(self.dir, "code.lua", "print('a(b')\n")
        self.assertEqual(tools.search_files(self.cfg, "a(b")["count"], 1)

    def test_regex_and_case_sensitivity(self):
        self.assertTrue(tools.search_files(self.cfg, "h.llo", regex=True)["count"] >= 2)
        self.assertEqual(tools.search_files(self.cfg, "hello", case_sensitive=True)["count"], 1)
        self.assertEqual([hit["path"] for hit in tools.search_files(
            self.cfg, "hello", case_sensitive=True)["hits"]], ["src/one.lua"])
        self.assertEqual([hit["path"] for hit in tools.search_files(
            self.cfg, "Hello", case_sensitive=True)["hits"]], ["src/two.txt"])

    def test_a_bad_regex_is_refused(self):
        self.assertIn("not a valid regular expression",
                      self.refusal(tools.search_files, "a([", None, True))

    def test_a_file_glob_narrows_the_search(self):
        result = tools.search_files(self.cfg, "hi", file_glob="*.md")
        self.assertEqual([hit["path"] for hit in result["hits"]], ["src/three.md"])

    def test_binary_files_are_skipped_and_counted(self):
        self.assertEqual(tools.search_files(self.cfg, "hello")["files_skipped_binary"], 1)

    def test_the_result_cap_is_reported(self):
        write(self.dir, "many.txt", "".join("needle %d\n" % n for n in range(50)))
        result = tools.search_files(self.cfg, "needle", max_results=5)
        self.assertEqual(result["count"], 5)
        self.assertTrue(result["truncated"])
        self.assertIn("cap", result["note"])


class RemoveTests(ToolTestCase):
    def test_deletion_is_off_by_default(self):
        write(self.dir, "a.txt", "x")
        self.assertIn("refuses deletions", self.refusal(tools.remove_path, "a.txt"))
        self.assertTrue(os.path.exists(os.path.join(self.dir, "a.txt")))

    def test_deletion_works_when_the_policy_allows_it(self):
        self.cfg["allow_remove"] = True
        write(self.dir, "a.txt", "x")
        write(self.dir, "tree/deep/file.txt", "y")
        self.assertTrue(tools.remove_path(self.cfg, "a.txt")["removed"])
        self.assertFalse(os.path.exists(os.path.join(self.dir, "a.txt")))
        self.assertIn("recursive", self.refusal(tools.remove_path, "tree"))
        tools.remove_path(self.cfg, "tree", recursive=True)
        self.assertFalse(os.path.exists(os.path.join(self.dir, "tree")))

    def test_the_working_directories_are_never_removed(self):
        self.cfg["allow_remove"] = True
        write(self.dir, "a.txt", "x")
        self.assertIn("refusing to delete", self.refusal(tools.remove_path, ".", recursive=True))


# ---------------------------------------------------------------------------
# Web
# ---------------------------------------------------------------------------

class _Handler(BaseHTTPRequestHandler):
    """A stand-in web server: whatever the test puts in `routes` is served."""

    routes = {}
    hits = []

    def log_message(self, *_args):
        pass

    def _answer(self):
        _Handler.hits.append(self.path)
        path = self.path.split("?")[0]
        route = _Handler.routes.get(path)
        if route is None:
            self.send_error(404, "no route")
            return
        body, content_type, status = route[:3]
        if isinstance(body, str):
            body = body.encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        for name, value in (route[3] if len(route) > 3 else {}).items():
            self.send_header(name, value)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        self._answer()

    def do_POST(self):
        length = int(self.headers.get("Content-Length") or 0)
        _Handler.hits.append(self.path + " " + self.rfile.read(length).decode("utf-8"))
        self._answer()


class WebTestCase(ToolTestCase):
    """Adds a local HTTP server; fetch tests opt in with allow_private()."""

    def setUp(self):
        super().setUp()
        self.servers = []

    def tearDown(self):
        for server in self.servers:
            server.shutdown()
            server.server_close()
        super().tearDown()

    def serve(self, routes):
        _Handler.routes = routes
        _Handler.hits = []
        server = ThreadingHTTPServer(("127.0.0.1", 0), _Handler)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        self.servers.append(server)
        return "http://127.0.0.1:" + str(server.server_address[1])

    def allow_private(self):
        self.cfg["fetch_allow_private"] = True


class WebSearchTests(WebTestCase):
    def test_searxng_results_are_normalised(self):
        base = self.serve({"/search": (json.dumps({
            "results": [{"title": "KoReader", "url": "https://koreader.rocks",
                         "content": "An e-book reader", "score": 3.5},
                        {"title": "<b>Second</b>", "url": "https://example.com/2",
                         "content": "With &amp; entities"}],
            "answers": [{"answer": "KOReader is an e-book reader"}],
        }), "application/json", 200)})
        self.cfg["search"] = {"provider": "searxng", "searxng_url": base}
        result = tools.web_search(self.cfg, "koreader")
        self.assertEqual(result["provider"], "searxng")
        self.assertEqual(result["count"], 2)
        self.assertEqual(result["results"][0]["url"], "https://koreader.rocks")
        self.assertEqual(result["results"][1]["title"], "Second")
        self.assertEqual(result["results"][1]["snippet"], "With & entities")
        self.assertIn("e-book reader", result["answer"])
        self.assertIn("q=koreader", _Handler.hits[0])
        self.assertIn("format=json", _Handler.hits[0])

    def test_searxng_without_an_address_says_what_to_do(self):
        self.cfg["search"] = {"provider": "searxng"}
        self.cfg["fetch_allow_private"] = True
        message = self.refusal(tools.web_search, "anything")
        self.assertIn("no SearXNG address", message)
        self.assertIn("searxng_url", message)

    def test_tavily_answer_and_results(self):
        base = self.serve({"/search": (json.dumps({
            "answer": "Raspberry Pi 5 has a 16nm SoC",
            "results": [{"title": "Pi 5", "url": "https://rpi.com/5", "content": "text"}],
        }), "application/json", 200)})
        self.cfg["search"] = {"provider": "tavily", "api_key": "k"}
        # Tavily's endpoint is fixed, so point the module at the stand-in.
        original = tools._http_json
        tools._http_json = lambda url, **kwargs: original(base + "/search", **kwargs)
        try:
            result = tools.web_search(self.cfg, "raspberry pi 5")
        finally:
            tools._http_json = original
        self.assertEqual(result["count"], 1)
        self.assertIn("16nm", result["answer"])

    def test_a_missing_api_key_is_explained(self):
        self.cfg["search"] = {"provider": "tavily"}
        self.assertIn("no API key", self.refusal(tools.web_search, "anything"))
        self.cfg["search"] = {"provider": "brave"}
        self.assertIn("no API key", self.refusal(tools.web_search, "anything"))

    def test_no_provider_configured_is_explained(self):
        message = self.refusal(tools.web_search, "anything")
        self.assertIn("no search provider", message)
        self.assertIn("searxng", message)

    def test_web_access_can_be_switched_off(self):
        self.cfg["allow_fetch"] = False
        self.assertIn("switched off", self.refusal(tools.web_search, "anything"))

    def test_an_empty_query_is_refused(self):
        self.cfg["search"] = {"provider": "searxng", "searxng_url": "http://localhost:1"}
        self.assertIn("no search query", self.refusal(tools.web_search, "   "))


class FetchTests(WebTestCase):
    PAGE = """<html><head><title>KOShell &amp; friends</title>
    <style>body { color: red }</style></head>
    <body><h1>Heading</h1><p>First paragraph.</p>
    <script>var hidden = "nope";</script>
    <p>Second<br>paragraph with <a href="https://example.com/more">a link</a>.</p>
    </body></html>"""

    def test_html_becomes_readable_text(self):
        base = self.serve({"/page": (self.PAGE, "text/html; charset=utf-8", 200)})
        self.allow_private()
        result = tools.fetch_url(self.cfg, base + "/page")
        self.assertEqual(result["status"], 200)
        self.assertEqual(result["title"], "KOShell & friends")
        self.assertIn("Heading", result["text"])
        self.assertIn("First paragraph.", result["text"])
        self.assertIn("Second\nparagraph", result["text"])
        self.assertNotIn("nope", result["text"])
        self.assertNotIn("color: red", result["text"])
        self.assertEqual(result["links"], ["https://example.com/more"])
        self.assertIn("extracted from HTML", result["format"])

    def test_json_is_pretty_printed(self):
        base = self.serve({"/data": ('{"b":2,"a":[1,2]}', "application/json", 200)})
        self.allow_private()
        result = tools.fetch_url(self.cfg, base + "/data")
        self.assertIn('"b": 2', result["text"])
        self.assertIn("\n", result["text"])

    def test_private_addresses_are_refused_by_default(self):
        base = self.serve({"/page": ("x", "text/html", 200)})
        message = self.refusal(tools.fetch_url, base + "/page")
        self.assertIn("own network", message)
        self.assertIn("fetch_allow_private", message)

    def test_a_redirect_to_a_private_address_is_refused(self):
        # The first hop looks public (stubbed), the redirect lands on
        # localhost: checking only the first URL would fetch it.
        base = self.serve({
            "/redir": ("", "text/html", 302,
                       {"Location": "http://localhost/secret"}),
            "/secret": ("secret", "text/plain", 200),
        })
        with unittest.mock.patch.object(
                tools, "is_private_address",
                side_effect=lambda host: host == "localhost"):
            message = self.refusal(tools.fetch_url, base + "/redir")
        self.assertIn("own network", message)

    def test_only_http_urls_are_fetched(self):
        self.allow_private()
        self.assertIn("only http and https", self.refusal(tools.fetch_url, "file:///etc/passwd"))
        self.assertIn("no URL", self.refusal(tools.fetch_url, "not-a-url"))

    def test_long_pages_are_cut_and_say_so(self):
        page = "<html><body><p>" + ("word " * 5000) + "</p></body></html>"
        base = self.serve({"/big": (page, "text/html", 200)})
        self.allow_private()
        result = tools.fetch_url(self.cfg, base + "/big", max_chars=500)
        self.assertEqual(len(result["text"]), 500)
        self.assertTrue(result["truncated"])
        self.assertIn("was cut at 500", result["note"])

    def test_an_http_error_is_reported_plainly(self):
        base = self.serve({"/ok": ("fine", "text/plain", 200)})
        self.allow_private()
        message = self.refusal(tools.fetch_url, base + "/missing")
        self.assertIn("HTTP 404", message)

    def test_web_access_can_be_switched_off(self):
        self.cfg["allow_fetch"] = False
        self.assertIn("switched off", self.refusal(tools.fetch_url, "https://example.com"))

    def test_private_detection_covers_the_usual_places(self):
        for host in ["localhost", "127.0.0.1", "10.0.0.5", "192.168.1.10",
                     "172.16.4.4", "169.254.1.1", "::1"]:
            self.assertTrue(tools.is_private_address(host), host)
        # A public name is judged by what it resolves to, so stub DNS:
        # the real answer depends on the network running the test (some
        # resolvers map every name into a private proxy range).
        public = [(2, 1, 6, "", ("93.184.216.34", 0))]
        with unittest.mock.patch.object(tools.socket, "getaddrinfo",
                                        return_value=public):
            self.assertFalse(tools.is_private_address("example.com"))
        rebinding = [(2, 1, 6, "", ("93.184.216.34", 0)),
                     (2, 1, 6, "", ("192.168.1.10", 0))]
        with unittest.mock.patch.object(tools.socket, "getaddrinfo",
                                        return_value=rebinding):
            self.assertTrue(tools.is_private_address("example.com"))


if __name__ == "__main__":
    unittest.main(verbosity=2)
