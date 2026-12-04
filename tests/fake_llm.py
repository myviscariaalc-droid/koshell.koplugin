#!/usr/bin/env python3
"""A scripted stand-in for an AI provider, for the KOShell plugin tests.

It speaks just enough of the OpenAI chat/completions shape to drive a whole
KOShell session, and it lets the test decide what the model "says" next:

    POST /script   {"responses": [ {message}, {message}, ... ]}   queue them
    POST /reset    forget the queue and the log
    GET  /requests the request bodies KOShell has sent, in order

Each queued entry is returned as choices[0].message. When the queue is empty the
server answers with a plain final answer, so a test that under-scripts a session
still ends instead of hanging.

For the Lua tests: start it, point KOShell at it, and POST the script.
"""

from __future__ import annotations

import argparse
import json
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

VERSION = "1.0.0"
DEFAULT_FINAL = {"content": "I have finished. Nothing else was needed.",
                 "role": "assistant"}


class State:
    def __init__(self):
        self.lock = threading.Lock()
        self.responses = []
        self.requests = []

    def push(self, responses):
        with self.lock:
            self.responses.extend(responses)

    def next_response(self):
        with self.lock:
            if self.responses:
                return self.responses.pop(0)
            return dict(DEFAULT_FINAL)

    def record(self, body):
        with self.lock:
            self.requests.append(body)

    def reset(self):
        with self.lock:
            self.responses = []
            self.requests = []


STATE = State()


class Handler(BaseHTTPRequestHandler):
    server_version = "FakeLLM/" + VERSION
    sys_version = ""

    def log_message(self, *_args):
        pass

    def _send(self, code, payload):
        body = json.dumps(payload).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _body(self):
        try:
            length = int(self.headers.get("Content-Length") or 0)
        except ValueError:
            return {}
        if length <= 0:
            return {}
        try:
            return json.loads(self.rfile.read(length).decode("utf-8"))
        except (ValueError, UnicodeDecodeError):
            return {}

    def do_GET(self):
        path = self.path.split("?")[0]
        if path == "/requests":
            with STATE.lock:
                self._send(200, {"requests": STATE.requests})
            return
        if path == "/health":
            self._send(200, {"version": VERSION, "queued": len(STATE.responses)})
            return
        if path == "/v1/models":
            self._send(200, {"data": [{"id": "fake-model-large"}, {"id": "fake-model-small"}]})
            return
        if path == "/webpage":
            # The shape that used to arrive as "the provider returned something
            # that isn't JSON": a page, not an answer.
            page = b"<!DOCTYPE html><html><body>Sign in</body></html>"
            self.send_response(200)
            self.send_header("Content-Type", "text/html")
            self.send_header("Content-Length", str(len(page)))
            self.end_headers()
            self.wfile.write(page)
            return
        self._send(404, {"error": {"message": "no such endpoint"}})

    def do_POST(self):
        path = self.path.split("?")[0]
        body = self._body()
        if path == "/script":
            STATE.push(body.get("responses") or [])
            self._send(200, {"queued": len(STATE.responses)})
            return
        if path == "/reset":
            STATE.reset()
            self._send(200, {"ok": True})
            return
        if path == "/redirect/chat/completions":
            # The shape a provider answers when it has moved an endpoint. The
            # request has a body, so a client that does not follow redirects
            # sees the redirect itself — and calls it "not JSON".
            STATE.record({
                "__redirect__": path,
                "authorization": self.headers.get("Authorization"),
                "accept_encoding": self.headers.get("Accept-Encoding"),
                "body": body,
            })
            self.send_response(307)
            self.send_header("Location", "/v1/chat/completions")
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        if path.endswith("/chat/completions"):
            STATE.record(body)
            message = STATE.next_response()
            self._send(200, {
                "id": "chatcmpl-fake",
                "object": "chat.completion",
                "model": body.get("model", "fake"),
                "choices": [{"index": 0, "message": message, "finish_reason": "stop"}],
                "usage": {"prompt_tokens": 1, "completion_tokens": 1, "total_tokens": 2},
            })
            return
        if path.endswith("/responses"):
            STATE.record(body)
            message = STATE.next_response()
            if body.get("stream"):
                output = message.get("output") or []
                events = [{"type": "response.output_item.done", "output_index": index, "item": item}
                          for index, item in enumerate(output)]
                events.append({"type": "response.completed", "response": {"status": "completed", "output": []}})
                data = ("".join("data: " + json.dumps(event) + "\n\n" for event in events) + "data: [DONE]\n\n").encode()
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)
                return
            if "output" in message:
                self._send(200, message)
                return
            output = []
            for call in message.get("tool_calls") or []:
                function = call.get("function") or call
                output.append({"type": "function_call", "call_id": call.get("id"),
                               "name": function.get("name"), "arguments": function.get("arguments", "{}")})
            if message.get("content"):
                output.append({"type": "message", "role": "assistant", "content": [
                    {"type": "output_text", "text": message["content"]}]})
            self._send(200, {"id": "resp-fake", "object": "response", "output": output})
            return
        self._send(404, {"error": {"message": "no such endpoint"}})


def main(argv=None):
    parser = argparse.ArgumentParser(description="Scripted fake AI provider")
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=8791)
    args = parser.parse_args(argv)

    server = ThreadingHTTPServer((args.host, args.port), Handler)
    print("fake LLM on http://%s:%d" % (args.host, server.server_address[1]), flush=True)
    try:
        server.serve_forever(poll_interval=0.1)
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
