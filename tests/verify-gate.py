#!/usr/bin/env python3
"""The web gate against a guest that tries to get around it. No internet needed: "public" is faked for one test server."""
import base64
import http.server
import importlib.util
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import threading
import time

ROOT = Path(__file__).resolve().parent.parent
sys.dont_write_bytecode = True
folder = Path(tempfile.mkdtemp())
os.environ["AI_VAULT_SETTINGS"] = str(folder / "settings.json")
spec = importlib.util.spec_from_file_location("gate", ROOT / "bin/ai-vault-gate.py")
gate = importlib.util.module_from_spec(spec)
spec.loader.exec_module(gate)
TOKEN = "t" * 48


def switch(isolated):
    (folder / "new").write_text(json.dumps({"network_isolation": isolated}))
    (folder / "new").replace(folder / "settings.json")


class Site(http.server.BaseHTTPRequestHandler):
    seen = []

    def do_GET(self):
        self.seen.append((self.path, dict(self.headers)))
        self.send_response(200)
        self.end_headers()
        self.wfile.write(b"hello")

    def log_message(self, *_):
        pass


site = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Site)
threading.Thread(target=site.serve_forever, daemon=True).start()
echo = socket.create_server(("127.0.0.1", 0))


def keep_open():
    while True:
        side, _ = echo.accept()
        threading.Thread(target=lambda s=side: [s.sendall(d) for d in iter(lambda: s.recv(100), b"")], daemon=True).start()


threading.Thread(target=keep_open, daemon=True).start()
lookups, real = [], socket.getaddrinfo


def names(host, port, *rest, **more):
    lookups.append(host)
    fake = {"site.example": "93.184.215.14", "rebind.example": "192.168.1.1", "mixed.example": "::ffff:127.0.0.1"}
    if host in fake:
        family = socket.AF_INET6 if ":" in fake[host] else socket.AF_INET
        return [(family, socket.SOCK_STREAM, 6, "", (fake[host], port))]
    return real(host, port, *rest, **more)


class Side(socket.socket):
    def connect(self, address):
        assert address[0] == "93.184.215.14", f"connected to {address}"
        super().connect(("127.0.0.1", address[1]))


listener = socket.create_server(("127.0.0.1", 0))
one = gate.Gate(TOKEN, f"127.0.0.1:{site.server_port}")
threading.Thread(target=one.serve, args=(listener,), daemon=True).start()
GOOD = "Proxy-Authorization: Basic " + base64.b64encode(f"vault:{TOKEN}".encode()).decode() + "\r\n"


def ask(first, headers=GOOD, more=b""):
    side = socket.create_connection(listener.getsockname(), 5)
    side.settimeout(5)
    side.sendall(f"{first}\r\n{headers}\r\n".encode() + more)
    return side, side.recv(4096)


class Patched:  # only the gate sees the fake names and the fake route
    def __getattr__(self, name):
        return {"getaddrinfo": names, "socket": Side}.get(name) or getattr(socket, name)


gate.socket = Patched()
port, echo_port = site.server_port, echo.getsockname()[1]

switch(True)
assert b"403" in ask(f"CONNECT site.example:{echo_port} HTTP/1.1")[1]
assert b"403" in ask(f"GET http://secret-data.site.example/ HTTP/1.1")[1]
assert not lookups, "a name was looked up while the gate is closed"
print("PASS: closed: no connection and no name lookup")
assert b"200" in ask(f"GET http://127.0.0.1:{port}/health HTTP/1.1")[1]
assert b"403" in ask(f"CONNECT 127.0.0.1:{echo_port} HTTP/1.1")[1]
print("PASS: closed: ai-proxy stays reachable, other ports of the Mac do not")

switch(False)
for headers in ("", GOOD.replace("Basic ", "Basic x"), GOOD + GOOD):
    assert b"407" in ask(f"CONNECT site.example:{echo_port} HTTP/1.1", headers)[1]
for host in ("127.0.0.1", "localhost", "0.0.0.0", "[::1]", "[::ffff:127.0.0.1]", "10.0.0.1", "192.168.1.1", "172.16.0.1",
             "169.254.169.254", "100.100.1.1", "224.0.0.1", "2130706433", "0x7f.1", "[fe80::1]", "[fd00::1]", "[2002:7f00:1::]",
             "[64:ff9b::127.0.0.1]", "[64:ff9b::192.168.1.1]", "[::127.0.0.1]", "[::ffff:192.168.1.1]",
             "rebind.example", "mixed.example"):
    answer = ask(f"CONNECT {host}:{echo_port} HTTP/1.1")[1]
    assert answer.split()[1] in (b"403", b"502", b"400"), (host, answer)
for first in ("CONNECT site.example HTTP/1.1", "GET / HTTP/1.1", "GET ftp://site.example/ HTTP/1.1", "junk",
              "CONNECT a@b.example:1 HTTP/2", "CONNECT site.example:99999 HTTP/1.1"):
    assert b"400" in ask(first)[1], first
for size, wanted in ((gate.MAX_HEAD, b"200"), (gate.MAX_HEAD + 1, b"400"), (70000, b"400"), (200000, b"400")):
    first = f"CONNECT site.example:{echo_port} HTTP/1.1"
    fill = "X: " + "x" * (size - len(first) - 2 - len(GOOD) - 3)  # the whole head without its last empty line
    try:
        answer = ask(first, GOOD + fill + "\r\n")[1]
    except (ConnectionResetError, BrokenPipeError):
        answer = b"- 400 closed while the rest was still sent"
    assert wanted in answer, (size, answer)
print("PASS: open: a head of 64 KiB is accepted, one more byte is not")
print("PASS: open: wrong keys, this Mac, the local network, disguised addresses and bad requests are refused")

Site.seen.clear()
side, answer = ask(f"GET http://site.example:{port}/a?b=c HTTP/1.1", GOOD + "Host: site.example\r\nConnection: keep-alive\r\n")
while part := side.recv(4096):
    answer += part
path, headers = Site.seen[0]
assert b"hello" in answer and path == "/a?b=c" and "Proxy-Authorization" not in headers, (answer, headers)
tunnel, answer = ask(f"CONNECT site.example:{echo_port} HTTP/1.1")
assert b"200" in answer
tunnel.sendall(b"ping")
assert tunnel.recv(10) == b"ping"
print("PASS: open: web requests and tunnels work, and the session key is not passed on")

started = time.monotonic()
switch(True)
assert tunnel.recv(10) == b""
print(f"PASS: switching on cuts an open connection after {time.monotonic() - started:.1f} s")
(folder / "settings.json").write_text("{")
assert b"403" in ask(f"CONNECT site.example:{echo_port} HTTP/1.1")[1]
print("PASS: damaged switches keep the gate closed")

owner = subprocess.Popen(["sleep", "60"])
child = subprocess.Popen([sys.executable, "-I", ROOT / "bin/ai-vault-gate.py", "--ready-file", folder / "ready",
                          "--stop-with-pid", str(owner.pid)], env={**os.environ, "AI_VAULT_GATE_TOKEN": TOKEN})
while not (folder / "ready").exists():
    time.sleep(0.05)
with socket.create_connection(("127.0.0.1", json.loads((folder / "ready").read_text())["port"])):
    pass
owner.kill()
owner.wait()
assert child.wait(5) == 0
print("PASS: the gate ends with its terminal")
