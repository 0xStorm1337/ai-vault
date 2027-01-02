#!/usr/bin/env python3
"""The web gate: the only way out of a VM or container that was started with network isolation.

It runs on the Mac, outside the guest, as an HTTP proxy for one session. While network isolation is on it
refuses everything and cuts open connections. While it is off it connects to public internet addresses only:
never to this Mac or the local network. The address is checked after the name lookup, and that same address is
used, so a name cannot point somewhere else in between. Names are not looked up while the gate is closed,
because a lookup can carry data out.
"""
import argparse
import base64
import errno
import hmac
import ipaddress
import json
import os
import re
import socket
import sys
import threading
import time
from urllib.parse import urlsplit

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import ai_vault_switches as switches  # noqa: E402

MAX_HEAD = 64 * 1024
MAX_CONNECTIONS = 256
CHECK_SECONDS = 0.5
HOST = re.compile(r"[A-Za-z0-9._-]{1,253}|[0-9A-Fa-f:.]{2,45}")


class Refused(Exception):
    def __init__(self, status, text, headers=""):
        super().__init__(text)
        self.status, self.headers = status, headers


def is_open():
    return not switches.is_on("network_isolation")


def public_addresses(host, port):
    found = []
    try:
        answers = socket.getaddrinfo(host, port, type=socket.SOCK_STREAM)
    except (OSError, UnicodeError) as error:
        raise Refused("502 Bad Gateway", "The name was not found.") from error
    for family, _, _, _, address in answers:
        ip = ipaddress.ip_address(address[0].split("%")[0])
        ip = getattr(ip, "ipv4_mapped", None) or getattr(ip, "sixtofour", None) or ip
        if ip.is_global and not ip.is_multicast and not ip.is_reserved:  # reserved: also IPv4 inside IPv6, like NAT64
            found.append((family, address))
    if not found:
        raise Refused("403 Forbidden", "ai-vault allows only public internet addresses here.")
    return found


class Gate:
    def __init__(self, token, ai_proxy="", networks=()):
        self.password = b"Basic " + base64.b64encode(b"vault:" + token.encode())
        self.ai_proxy, self.networks = ai_proxy, networks
        self.tunnels, self.lock = set(), threading.Lock()
        self.slots = threading.BoundedSemaphore(MAX_CONNECTIONS)

    def watch(self):
        while True:
            time.sleep(CHECK_SECONDS)
            if not is_open():
                with self.lock:
                    for pair in self.tunnels:
                        for side in pair:
                            close(side)

    def connect(self, host, port):
        """Returns the connection, and whether it goes to the internet."""
        if not HOST.fullmatch(host) or not 0 < port < 65536:
            raise Refused("400 Bad Request", "Invalid address.")
        # Some programs ignore NO_PROXY. The guest may use its own ai-proxy anyway.
        if self.ai_proxy and f"{host}:{port}" == self.ai_proxy:
            return socket.create_connection((host, port), 10), False
        if not is_open():
            raise Refused("403 Forbidden", "Network isolation is on in ai-vault, so there is no internet access.")
        for family, address in public_addresses(host, port):
            side = socket.socket(family, socket.SOCK_STREAM)
            side.settimeout(10)
            try:
                side.connect(address)
                return side, True
            except OSError:
                side.close()
        raise Refused("502 Bad Gateway", "The server did not answer.")

    def request(self, client):
        head = b""
        while b"\r\n\r\n" not in head:
            part = client.recv(8192)
            if not part or len(head) > MAX_HEAD:
                raise Refused("400 Bad Request", "Invalid request.")
            head += part
        head, _, rest = head.partition(b"\r\n\r\n")
        if len(head) > MAX_HEAD:  # the end can arrive together with too much
            raise Refused("400 Bad Request", "Invalid request.")
        first, *lines = head.split(b"\r\n")
        headers = [line.partition(b":") for line in lines]
        given = [value.strip() for name, _, value in headers if name.lower() == b"proxy-authorization"]
        if len(given) != 1 or not hmac.compare_digest(given[0], self.password):
            raise Refused("407 Proxy Authentication Required", "Wrong session key.",
                          'Proxy-Authenticate: Basic realm="ai-vault"\r\n')
        try:
            method, target, version = first.decode("ascii").split(" ")
            if version not in ("HTTP/1.0", "HTTP/1.1"):
                raise ValueError(version)
            url = urlsplit("//" + target if method == "CONNECT" else target)
            host, port = url.hostname or "", url.port or (0 if method == "CONNECT" else 80)
        except ValueError as error:
            raise Refused("400 Bad Request", "Invalid request.") from error
        if method == "CONNECT":
            return host, port, None, rest
        if url.scheme != "http":
            raise Refused("400 Bad Request", "Only http and CONNECT are supported.")
        path = (url.path or "/") + ("?" + url.query if url.query else "")
        kept = [name + colon + value for name, colon, value in headers
                if not name.lower().startswith(b"proxy-") and name.lower() != b"connection"]
        start = f"{method} {path} {version}".encode("ascii")
        return host, port, b"\r\n".join([start, *kept, b"Connection: close"]) + b"\r\n\r\n" + rest, b""

    def handle(self, client, address):
        server = pair = None
        try:
            if self.networks and not any(ipaddress.ip_address(address[0]) in net for net in self.networks):
                return
            client.settimeout(30)
            host, port, forward, rest = self.request(client)
            server, internet = self.connect(host, port)
            if internet:
                with self.lock:  # the switch can have changed during the connect
                    if not is_open():
                        raise Refused("403 Forbidden", "Network isolation is on in ai-vault.")
                    pair = (client, server)
                    self.tunnels.add(pair)
            for side in (client, server):
                side.settimeout(None)
            if forward is None:
                client.sendall(b"HTTP/1.1 200 Connection established\r\n\r\n")
            server.sendall(forward or rest)
            up = threading.Thread(target=copy, args=(client, server), daemon=True)
            up.start()
            copy(server, client)
            up.join(30)
        except Refused as error:
            text = f"{error}\n".encode()
            try:
                client.sendall(f"HTTP/1.1 {error.status}\r\n{error.headers}Content-Type: text/plain\r\n"
                               f"Content-Length: {len(text)}\r\nConnection: close\r\n\r\n".encode() + text)
            except OSError:
                pass
        except (OSError, ValueError):
            pass
        finally:
            with self.lock:
                self.tunnels.discard(pair)
            for side in (client, server):
                if side:
                    close(side)
                    side.close()
            self.slots.release()

    def serve(self, listener):
        threading.Thread(target=self.watch, daemon=True).start()
        while True:
            client, address = listener.accept()
            if self.slots.acquire(blocking=False):
                threading.Thread(target=self.handle, args=(client, address), daemon=True).start()
            else:
                client.close()


def close(side):
    try:
        side.shutdown(socket.SHUT_RDWR)
    except OSError:
        pass


def copy(source, target):
    try:
        while data := source.recv(65536):
            target.sendall(data)
        target.shutdown(socket.SHUT_WR)
    except OSError:
        close(source)
        close(target)


def stop_with(pid):
    while True:
        time.sleep(1)
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            os._exit(0)
        except PermissionError:
            pass


def main():
    parser = argparse.ArgumentParser(description="Web access for one isolated session. The token comes from AI_VAULT_GATE_TOKEN.")
    parser.add_argument("--bind", default="127.0.0.1")
    parser.add_argument("--allow-cidr", action="append", default=[])
    parser.add_argument("--fallback-bind-any", action="store_true")
    parser.add_argument("--ai-proxy", default="", help="host:port that stays reachable")
    parser.add_argument("--ready-file", required=True)
    parser.add_argument("--stop-with-pid", type=int, default=0)
    args = parser.parse_args()
    token = os.environ.pop("AI_VAULT_GATE_TOKEN", "")
    if len(token) < 32:
        parser.error("no token")
    listener = socket.socket()
    try:
        listener.bind((args.bind, 0))
    except OSError as error:
        # The bridge of a container network appears with its first container.
        if error.errno != errno.EADDRNOTAVAIL or not args.fallback_bind_any or not args.allow_cidr:
            raise
        listener.bind(("0.0.0.0", 0))
    listener.listen(64)
    if args.stop_with_pid:
        threading.Thread(target=stop_with, args=(args.stop_with_pid,), daemon=True).start()
    with open(args.ready_file + ".new", "w", encoding="utf-8") as handle:
        json.dump({"port": listener.getsockname()[1]}, handle)
    os.replace(args.ready_file + ".new", args.ready_file)
    Gate(token, args.ai_proxy, [ipaddress.ip_network(net) for net in args.allow_cidr]).serve(listener)


if __name__ == "__main__":
    main()
