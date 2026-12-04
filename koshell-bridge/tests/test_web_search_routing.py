"""Search regressions with recorded backend responses, no external services."""
import json
from pathlib import Path
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import agent_tools as tools
import shell_bridge as bridge


class WebSearchRoutingTests(unittest.TestCase):
    def handler(self, cfg):
        handler = bridge.BridgeHandler.__new__(bridge.BridgeHandler)
        handler.cfg = cfg
        handler.client_address = ("127.0.0.1", 1)
        handler.audit = SimpleNamespace(record=lambda entry: None)
        handler.replies = []
        handler._send_json = lambda status, payload: handler.replies.append((status, payload))
        return handler

    def test_policy_recognizes_the_active_providers_own_key(self):
        for provider in ("tavily", "exa", "brave", "serper", "firecrawl"):
            with self.subTest(provider=provider):
                cfg = bridge.default_config()
                cfg["search"] = {"provider": provider, "keys": {provider: "private-search-key"}}
                handler = self.handler(cfg)
                handler._policy()
                status, payload = handler.replies[-1]
                self.assertEqual(status, 200)
                self.assertTrue(payload["search"]["has_key"])
                self.assertNotIn("private-search-key", json.dumps(payload))

    def test_another_providers_key_does_not_enable_search(self):
        cfg = bridge.default_config()
        cfg["search"] = {"provider": "exa", "keys": {"tavily": "tavily-only-key"}}
        handler = self.handler(cfg)
        handler._policy()
        self.assertFalse(handler.replies[-1][1]["search"]["has_key"])

    def test_firecrawl_settings_keep_the_key_in_its_provider_slot(self):
        with tempfile.TemporaryDirectory() as directory:
            cfg = bridge.default_config()
            cfg["state_file"] = str(Path(directory) / "state.json")
            handler = self.handler(cfg)
            handler._config_search({"provider": "firecrawl", "api_key": "firecrawl-test-key"})
            self.assertEqual(cfg["search"]["keys"]["firecrawl"], "firecrawl-test-key")
            self.assertTrue(handler.replies[-1][1]["search"]["has_key"])
            self.assertNotIn("firecrawl-test-key", json.dumps(handler.replies))

    def test_search_uses_a_provider_key_without_a_shared_key(self):
        cfg = bridge.default_config()
        cfg["search"] = {"provider": "exa", "keys": {"exa": "exa-test-key"}}
        with patch.object(tools, "_http_json", return_value={"results": [{"title": "Docs", "url": "https://example.com", "text": "Current API"}]}) as request:
            result = tools.web_search(cfg, "library API", max_results=3)
        self.assertEqual(result["count"], 1)
        self.assertEqual(request.call_args.kwargs["headers"]["x-api-key"], "exa-test-key")
        self.assertNotIn("exa-test-key", json.dumps(result))

    def test_duckduckgo_retries_bot_check_through_the_lite_endpoint(self):
        cfg = bridge.default_config()
        cfg["search"] = {"provider": "duckduckgo"}
        responses = [{"body": b'<form id="challenge-form">Bot check</form>'},
                     {"body": b'<a class="result-link" href="https://example.com">Documentation</a><td class="result-snippet">Current API</td>'}]
        with patch.object(tools, "http_request", side_effect=responses) as request:
            result = tools.web_search(cfg, "Lua documentation")
        self.assertEqual(result["count"], 1)
        self.assertEqual(result["results"][0]["snippet"], "Current API")
        self.assertEqual(request.call_count, 2)
        self.assertIn("lite.duckduckgo.com", request.call_args.args[0])

    def test_bot_checks_and_unreadable_pages_are_failures(self):
        cfg = bridge.default_config()
        cfg["search"] = {"provider": "duckduckgo"}
        for body in (b'<div class="anomaly-modal">Captcha</div>', b'<html>Sign in</html>'):
            with self.subTest(body=body), patch.object(tools, "http_request", return_value={"body": body}):
                with self.assertRaisesRegex(tools.ToolError, "Web search settings"):
                    tools.web_search(cfg, "Lua")

    def test_real_empty_search_results_are_returned_without_retry(self):
        cfg = bridge.default_config()
        cfg["search"] = {"provider": "duckduckgo"}
        with patch.object(tools, "http_request", return_value={"body": b'<div class="no-results">No results found</div>'}) as request:
            result = tools.web_search(cfg, "an unlikely query")
        self.assertEqual(result["count"], 0)
        self.assertEqual(request.call_count, 1)
        self.assertIn("no results", result["note"])


if __name__ == "__main__":
    unittest.main()
