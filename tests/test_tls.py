"""Exercise the plugin's HTTPS transport with real LuaSocket and LuaSec."""

import http.client
import http.server
import os
from pathlib import Path
import socketserver
import ssl
import subprocess
import tempfile
import threading
import unittest


ROOT = Path(__file__).resolve().parents[1]
BODY = b"A passage from the test reader.\n"
LUA = """
package.path = os.getenv("KOSHELL_PLUGIN_DIR") .. "/?.lua;" .. package.path
package.preload.logger = function() return {} end
local http = require("socket.http")
http.PROXY = os.getenv("TEST_PROXY")
local opts = { url = arg[1], cafile = arg[2], timeout = 4, connect_timeout = 2,
  headers = { Authorization = "Bearer test-only" } }
local client = require("koshell.api.http")
local ok, result, err
if arg[3] then
  ok, result, err = client.download(arg[3], opts)
else
  ok, result, err = client.request(opts)
end
assert(http.PROXY == os.getenv("TEST_PROXY"), "global proxy changed after request")
if not ok then io.stderr:write(tostring(err)); os.exit(1) end
assert(result.status == 200)
io.write(result.body or tostring(result.bytes))
"""


class Origin(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.server.requests.append((self.path, self.headers.get("Authorization"),
                                     self.headers.get("Proxy-Authorization")))
        self.send_response(200)
        self.send_header("Content-Length", str(len(BODY)))
        self.end_headers()
        self.wfile.write(BODY)

    def log_message(self, *args):
        pass


class HttpsFixture(socketserver.ThreadingTCPServer):
    daemon_threads = True

    def __init__(self, context, proxy=False):
        self.context = context
        self.is_proxy = proxy
        self.requests = []
        self.connects = []
        super().__init__(("127.0.0.1", 0), Origin)

    def finish_request(self, connection, address):
        connection.settimeout(5)
        if self.is_proxy:
            with connection.makefile("rb", buffering=0) as stream:
                first = stream.readline(1024)
                if not first:  # TCP preflight
                    return
                headers = http.client.parse_headers(stream)
                self.connects.append((first.split(), headers))
            connection.sendall(b"HTTP/1.1 200 Connection established\r\n\r\n")
        try:
            with self.context.wrap_socket(connection, server_side=True) as secure:
                super().finish_request(secure, address)
        except ssl.SSLError:
            pass  # Preflight or a client rejecting the certificate.


class TransportTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory()
        cls.addClassCleanup(cls.tmp.cleanup)
        cls.dir = Path(cls.tmp.name)
        cls.lua = cls.dir / "request.lua"
        cls.lua.write_text(LUA)
        (cls.dir / "san.cnf").write_text("subjectAltName=DNS:localhost\nextendedKeyUsage=serverAuth\n")
        for args in (
            ["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2", "-subj",
             "/CN=Test CA", "-keyout", "ca.key", "-out", "ca.pem"],
            ["req", "-newkey", "rsa:2048", "-nodes", "-subj", "/CN=localhost",
             "-keyout", "server.key", "-out", "server.csr"],
            ["x509", "-req", "-in", "server.csr", "-CA", "ca.pem", "-CAkey", "ca.key",
             "-CAcreateserial", "-days", "2", "-extfile", "san.cnf", "-out", "server.pem"],
        ):
            subprocess.run(["openssl", *args], cwd=cls.dir, check=True, capture_output=True)
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.load_cert_chain(cls.dir / "server.pem", cls.dir / "server.key")
        cls.origin, cls.proxy = HttpsFixture(context), HttpsFixture(context, proxy=True)
        for server in (cls.origin, cls.proxy):
            thread = threading.Thread(target=server.serve_forever, daemon=True)
            thread.start()
            cls.addClassCleanup(server.server_close)
            cls.addClassCleanup(server.shutdown)

    def request(self, host="localhost", trusted=True, download=None, proxy=False):
        env = dict(os.environ, KOSHELL_PLUGIN_DIR=str(ROOT / "koshell.koplugin"))
        env.pop("TEST_PROXY", None)
        port = self.origin.server_address[1]
        if proxy:
            env["TEST_PROXY"] = f"http://test:fixture@127.0.0.1:{self.proxy.server_address[1]}"
        args = ["luajit", str(self.lua), f"https://{host}:{port}/passage"]
        if trusted:
            args.append(str(self.dir / "ca.pem"))
        if download:
            args.append(str(download))
        return subprocess.run(args, env=env, capture_output=True, timeout=12)

    def test_trusted_dns_and_streaming(self):
        result = self.request()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, BODY)
        destination = self.dir / "book.txt"
        result = self.request(download=destination)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(destination.read_bytes(), BODY)
        self.assertEqual(int(result.stdout), len(BODY))

    def test_untrusted_ca_and_wrong_name_send_no_http(self):
        before = len(self.origin.requests)
        for options in (dict(trusted=False), dict(host="127.0.0.1")):
            with self.subTest(options=options):
                result = self.request(**options)
                self.assertNotEqual(result.returncode, 0, result.stderr)
                self.assertIn(b"certificate", result.stderr.lower())
        self.assertEqual(len(self.origin.requests), before)
        destination = self.dir / "rejected.txt"
        self.assertNotEqual(self.request(host="127.0.0.1", download=destination).returncode, 0)
        self.assertFalse(destination.exists())

    def test_proxy_authentication_stays_in_connect(self):
        result = self.request(proxy=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        method, headers = self.proxy.connects[-1]
        self.assertEqual(method[:2], [b"CONNECT", f"localhost:{self.origin.server_address[1]}".encode()])
        self.assertIsNone(headers.get("Authorization"))
        self.assertTrue(headers.get("Proxy-Authorization", "").startswith("Basic "))
        self.assertEqual(self.proxy.requests[-1], ("/passage", "Bearer test-only", None))
        before = len(self.proxy.requests)
        self.assertNotEqual(self.request(host="127.0.0.1", proxy=True).returncode, 0)
        self.assertEqual(len(self.proxy.requests), before)


if __name__ == "__main__":
    unittest.main()
