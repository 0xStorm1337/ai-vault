#!/usr/bin/env python3
"""
vault-ui: a local dashboard with the activity log and a button for each ai-vault command.

The page is served on 127.0.0.1 only. Guests cannot reach the Mac's loopback address. Every data
request needs the random key of this run, and requests for another host name are refused, so other web
pages cannot read the log or press a button. What the buttons can do is limited in ai_vault_actions.py.

It stops by itself when the vault is locked and no page has asked for data for 15 minutes.
Zero external dependencies (Python 3 standard library only).
"""

import argparse
import hmac
import http.server
import json
import os
from pathlib import Path
import secrets
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
import urllib.parse

HERE = Path(__file__).resolve().parent
sys.dont_write_bytecode = True
sys.path.insert(0, str(HERE))
import ai_vault_actions  # noqa: E402
import ai_vault_activity as activity  # noqa: E402

FILES = {
    "/": ("index.html", "text/html; charset=utf-8"),
    "/app.js": ("app.js", "text/javascript; charset=utf-8"),
    "/style.css": ("style.css", "text/css; charset=utf-8"),
    "/icon.svg": ("icon.svg", "image/svg+xml"),
}
IDLE_SECONDS = 15 * 60
IDLE_CHECK_SECONDS = 5
MAX_REPLY_BYTES = 4 * 1024 * 1024
VM_CACHE_SECONDS = 15
WAITING_CACHE_SECONDS = 1.5  # while a protection switch waits for a machine: the page asks every 2 seconds
STARTING_SECONDS = 180
MAX_REQUEST_BYTES = 1000
HOUR = 3600 * 1000


class Log:
    """Summaries of all sessions. Files are read from where the last read stopped."""

    def __init__(self, folder):
        self.folder = Path(folder)
        self._known = {}
        self._lock = threading.Lock()

    def path(self, session):
        if not activity.SESSION_ID.fullmatch(session):
            raise KeyError(session)
        return self.folder / (session + ".jsonl")

    def read(self, session, offset, limit=MAX_REPLY_BYTES):
        """Complete lines from offset. Returns (events, next offset, more to read)."""
        offset = max(0, offset)
        fd = os.open(self.path(session), os.O_RDONLY | os.O_NOFOLLOW)
        with os.fdopen(fd, "rb") as handle:
            size = os.fstat(fd).st_size
            handle.seek(offset)
            data = handle.read(limit)
        data = data[: data.rfind(b"\n") + 1]
        events = []
        for line in data.splitlines():
            try:
                event = json.loads(line)
            except ValueError:
                continue
            if isinstance(event, dict) and isinstance(event.get("t"), int):
                events.append(event)
        return events, offset + len(data), bool(data) and offset + len(data) < size

    def sessions(self):
        with self._lock:
            try:
                names = [n[:-6] for n in os.listdir(self.folder) if n.endswith(".jsonl")]
            except OSError:
                self._known.clear()
                return []
            names = {n for n in names if activity.SESSION_ID.fullmatch(n)}
            for gone in self._known.keys() - names:
                del self._known[gone]
            for name in names:
                summary = self._known.setdefault(name, {"id": name, "_offset": 0})
                try:
                    more = True
                    while more:
                        events, summary["_offset"], more = self.read(name, summary["_offset"])
                        for event in events:
                            self._add(summary, event)
                except OSError:
                    continue
            found = [s for s in self._known.values() if "start" in s]
            found.sort(key=lambda s: s["start"], reverse=True)
            latest = set()
            result = []
            for summary in found:
                public = {k: v for k, v in summary.items() if not k.startswith("_")}
                shell = (summary.get("_pid"), summary.get("_pidstart"))
                if "end" in summary:
                    public["state"] = "ended"
                # One terminal runs one session at a time: a newer one there means that this one is over.
                elif summary.get("_over") or shell in latest or not shell[0] or \
                        activity.process_start(shell[0]) != shell[1]:
                    summary["_over"] = True
                    public["state"] = "interrupted"
                else:
                    public["state"] = "running"
                latest.add(shell)
                result.append(public)
            return result

    @staticmethod
    def _add(s, event):
        kind = event.get("k")
        when = event["t"]
        s["last"] = max(s.get("last", 0), when)
        if kind == "start":
            s.update(start=when, _pid=event.get("pid"), _pidstart=event.get("pidstart"))
            for key in ("where", "vm", "os", "mode", "dir", "cmd", "proxy"):
                s[key] = event.get(key)
            s.update(counts={}, hours={}, agents=[], models=[], tokens={"in": 0, "out": 0, "cached": 0}, notes=[])
            return
        if "start" not in s:
            return
        counts = s["counts"]

        def count(name, amount=1):
            counts[name] = counts.get(name, 0) + amount

        if kind == "end":
            s["end"] = when
            s["status"] = event.get("status")
        elif kind == "tool":
            group = event.get("type") if event.get("type") in ("command", "edit", "read") else "web"
            count(group)
            hour = s["hours"].setdefault(str(when // HOUR * HOUR), {})
            hour[group] = hour.get(group, 0) + 1
        elif kind == "api":
            count("web")
            hour = s["hours"].setdefault(str(when // HOUR * HOUR), {})
            hour["web"] = hour.get("web", 0) + 1
        elif kind == "result":
            if event.get("ok") is False:
                count("failed")
        elif kind == "model":
            count("model")
            if event.get("unread"):
                count("unread")
            for key in s["tokens"]:
                if isinstance(event.get(key), int):
                    s["tokens"][key] += event[key]
            if event.get("model") and event["model"] not in s["models"]:
                s["models"].append(event["model"])
        elif kind == "limit":
            s["notes"].append("limit:" + str(event.get("what")))
            if event.get("what") in ("blocked", "file"):
                count(event["what"], event.get("missing") or 0)
        elif kind in ("proxy", "nofiles"):
            s["notes"].append(kind)
            if kind == "proxy":
                s["providers"] = event.get("providers")
        elif kind in ("blocked", "file", "git"):
            count(kind)
        if event.get("agent") and event["agent"] not in s["agents"]:
            s["agents"].append(event["agent"])


class Machines:
    def __init__(self, volume, lima):
        self.volume = volume
        self.lima = lima
        self._cached = self._boxes = (0.0, None)
        self._keep = VM_CACHE_SECONDS
        self._lock = threading.Lock()

    def list(self):
        """None means that Lima is missing or did not answer."""
        with self._lock:
            when, value = self._cached
            if time.monotonic() - when > self._keep or not when:
                value = self._ask()
                self._cached = (time.monotonic(), value)
            return value

    def fresh(self):
        with self._lock:
            self._cached = self._boxes = (0.0, None)
        return self.list()

    def mismatches(self, switches, locked):
        """What runs differently from each switch: without it when it is on, or still blocked when it is off.
        Also which VMs are starting with it, and which tools did not answer."""
        if not switches:
            return {}
        machines, boxes = [] if locked else self.list(), self._throwaway()
        unknown = [tool for tool, answer in (("Lima", machines), ("Apple container", boxes)) if answer is None]
        running = [vm for vm in machines or [] if vm["status"] not in ("Stopped", None) and
                   vm["name"] not in ai_vault_actions.BASES]
        found = [{**vm, "action": "stop", "folder": vm["mount"]} for vm in running] + \
                [{**box, "action": "stop-tmp"} for box in boxes or []]
        result = {}
        changed = ai_vault_actions.network_changed()
        # A web gate and a guard follow their switches, so only sessions without a gate stay blocked.
        blocked = [one for one in found if one["isolated"] is True and one["used"]]
        for switch, field in (("network_isolation", "isolated"), ("live_mount_guard", "guarded")):
            on, network = switches[switch], switch == "network_isolation"
            different = [one for one in found if one[field] is False] if on else \
                        [one for one in blocked if network and not one["gated"]]
            result[switch] = {
                "different": [{key: one[key] for key in ("name", "action", "folder")} for one in different],
                "starting": [vm["name"] for vm in running if switches[switch] and vm[field] == "starting"],
                # With web access now, or cut off from it since the switch was turned on.
                "gated": [one["name"] for one in blocked if one["gated"] and (not on or one["since"] < changed)]
                         if network else [],
                "unknown": unknown}
        waiting = any(one["different"] or one["starting"] for one in result.values())
        self._keep = WAITING_CACHE_SECONDS if waiting else VM_CACHE_SECONDS
        return result

    def _throwaway(self):
        with self._lock:
            when, value = self._boxes
            if time.monotonic() - when > self._keep or not when:
                value = ai_vault_actions.throwaway_containers()
                self._boxes = (time.monotonic(), value)
            return value

    def _vm_protection(self, name, mount):
        """True, False or "starting" for each switch. Written by _ai_vault_start_vm and _ai_vault_session_state."""
        folder = os.path.join(self.lima, str(name))
        states, since = [], time.time()
        try:
            for entry in os.scandir(os.path.join(folder, "ai-vault-sessions")):
                if entry.name.isdigit() and activity.process_start(int(entry.name)):
                    with open(entry.path, encoding="utf-8") as handle:
                        state = handle.read(100).strip()
                    # A start that was cut off must not look like a start for ever.
                    if not state.startswith("starting-") or time.time() - entry.stat().st_mtime < STARTING_SECONDS:
                        states.append(state)
                        since = min(since, entry.stat().st_mtime)
        except OSError:
            pass
        isolated = False
        try:
            with open(os.path.join(folder, "ha.pid"), encoding="utf-8") as handle:
                pid = str(int(handle.read(20)))
            with open(os.path.join(folder, "ai-vault-offline"), encoding="utf-8") as handle:
                record = handle.read(200).strip()
            started = " ".join(subprocess.run(["/bin/ps", "-o", "lstart=", "-p", pid], stdout=subprocess.PIPE, timeout=5,
                                              env={"TZ": "UTC0", "LC_ALL": "C"}, check=True).stdout.decode().split())
            isolated = bool(started) and " ".join(record.split()) == f"{pid} {started}"
        except (OSError, ValueError, subprocess.SubprocessError):
            pass
        sessions = [state.split() for state in states if state and not state.startswith("starting-")]
        guarded = not mount or any("guard" in session for session in sessions)
        starting = [state.split("-") for state in states if state.startswith("starting-")]
        return {"isolated": isolated or ("starting" if any(s[1:2] == ["1"] for s in starting) else False),
                "used": bool(sessions), "since": since, "gated": all("gate" in session for session in sessions),
                "guarded": guarded or ("starting" if any(s[2:3] == ["1"] for s in starting) else False)}

    def _ask(self):
        program = shutil.which("limactl") or shutil.which("limactl", path="/opt/homebrew/bin")
        if not program:
            return None
        if not os.path.isdir(self.lima):
            return []
        try:
            answer = subprocess.run([program, "list", "--json"], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                                    env={**os.environ, "LIMA_HOME": self.lima}, timeout=10, check=True).stdout
            machines = []
            for line in answer.splitlines():
                vm = json.loads(line)
                mounts = (vm.get("config") or {}).get("mounts") or []
                machines.append({
                    "name": vm.get("name"), "status": vm.get("status"), "cpus": vm.get("cpus"),
                    "memory": vm.get("memory"), "disk": vm.get("disk"),
                    "mount": mounts[0].get("location") if mounts else None,
                })
                machines[-1].update(self._vm_protection(vm.get("name"), machines[-1]["mount"]))
            return machines
        except (OSError, ValueError, AttributeError, subprocess.SubprocessError):
            return None


class Server(http.server.ThreadingHTTPServer):
    daemon_threads = True

    def __init__(self, volume, lima, port=0, demo=False, bundle=""):
        super().__init__(("127.0.0.1", port), Handler)
        self.volume = volume
        self.demo = demo
        self.key = secrets.token_urlsafe(32)
        self.log = Log(os.path.join(volume, "activity"))
        self.machines = Machines(volume, lima)
        self.actions = ai_vault_actions.Actions(volume, lima, bundle, self.machines.fresh)
        self._last_job = None
        self.last_used = time.monotonic()
        self.hosts = {f"127.0.0.1:{self.server_port}", f"localhost:{self.server_port}"}

    @property
    def url(self):
        # The part after # never leaves the browser.
        return f"http://127.0.0.1:{self.server_port}/#key={self.key}"

    def state(self):
        job = None if self.demo else self.actions.view()
        locked = self.actions.locking or not os.path.isdir(self.volume)
        # A finished job may have changed the machines.
        ended = job and job.get("ended") and job["id"]
        list_machines = self.machines.list
        if ended and ended != self._last_job:
            self._last_job, list_machines = ended, self.machines.fresh
        setup = DEMO_SETUP if self.demo else self.actions.setup()
        return {
            "now": activity.now_ms(), "locked": locked, "demo": self.demo, "job": job, "setup": setup,
            "sessions": [] if locked else self.log.sessions(),
            "machines": [] if locked else DEMO_MACHINES if self.demo else list_machines(),
            "mismatches": {} if self.demo else self.machines.mismatches(setup["protection"] or {}, locked),
        }

    @staticmethod
    def version():
        """Changes when ai-vault is updated. The pages are read from disk, so an old process would get new pages."""
        files = [*sorted(HERE.glob("*.py")), *sorted((HERE.parent / "ui").iterdir())]
        try:
            return [(file.name, file.stat().st_ino, file.stat().st_mtime_ns) for file in files]
        except OSError:
            return None

    def stop_when_idle(self):
        # A page in the background does not ask for data, so an open vault also counts as in use.
        started = self.version()
        while self.actions.busy or time.monotonic() - self.last_used < IDLE_SECONDS and self.version() == started:
            if not self.demo and os.path.isdir(self.volume):
                self.last_used = time.monotonic()
            time.sleep(IDLE_CHECK_SECONDS)
        self.shutdown()


class Handler(http.server.BaseHTTPRequestHandler):
    timeout = 30
    server_version = "vault-ui"
    sys_version = ""

    def log_message(self, *args):
        pass

    def _send(self, status, body, content_type="application/json"):
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header("Cross-Origin-Resource-Policy", "same-origin")
        self.send_header("Cross-Origin-Opener-Policy", "same-origin")
        self.send_header(
            "Content-Security-Policy",
            "default-src 'none'; script-src 'self'; style-src 'self'; img-src 'self'; connect-src 'self'; "
            "base-uri 'none'; form-action 'none'; frame-ancestors 'none'")
        self.end_headers()
        self.wfile.write(body)

    def _json(self, status, value):
        self._send(status, json.dumps(value).encode())

    def _allowed_host(self):
        # Another web page can point its own host name at 127.0.0.1. Its requests carry that name.
        if self.headers.get("Host") in self.server.hosts:
            return True
        self._json(403, {"error": "wrong_host"})
        return False

    def _has_key(self):
        key = self.headers.get("X-Vault-Key") or ""
        if hmac.compare_digest(key.encode("utf-8", "replace"), self.server.key.encode()):
            self.server.last_used = time.monotonic()
            return True
        self._json(401, {"error": "wrong_key"})
        return False

    def do_POST(self):
        """One button: {"action": name, "target": name}. The answer comes with the next /api/state."""
        self.close_connection = True  # a refused request may have an unread body
        if not self._allowed_host():
            return
        if self.headers.get("Origin") != "http://" + self.headers["Host"]:
            self._json(403, {"error": "wrong_origin"})
            return
        if not self._has_key():
            return
        if self.path != "/api/action":
            self._json(404, {"error": "not_found"})
            return
        if self.server.demo:
            self._json(403, {"error": "demo", "message": "The buttons do nothing with sample data."})
            return
        try:
            size = int(self.headers.get("Content-Length", ""))
            if not 0 < size <= MAX_REQUEST_BYTES:
                raise ValueError
            body = json.loads(self.rfile.read(size))
            action, target = body["action"], body.get("target", "")
            if not isinstance(action, str) or not isinstance(target, str):
                raise ValueError
        except (AttributeError, KeyError, RecursionError, TypeError, ValueError):
            self._json(400, {"error": "invalid_request"})
            return
        if action == "cancel":
            self.server.actions.cancel()
        else:
            try:
                self.server.actions.start(action, target)
            except ai_vault_actions.Refused as error:
                self._json(409, {"error": "refused", "message": str(error)})
                return
        self._json(202, {})

    def do_GET(self):
        server = self.server
        if not self._allowed_host():
            return
        try:
            url = urllib.parse.urlsplit(self.path)
            query = dict(urllib.parse.parse_qsl(url.query))
        except ValueError:
            self._json(400, {"error": "invalid_url"})
            return
        if url.path in FILES:
            name, content_type = FILES[url.path]
            self._send(200, (HERE.parent / "ui" / name).read_bytes(), content_type)
            return
        if not self._has_key():
            return
        if url.path == "/api/state":
            self._json(200, server.state())
        elif url.path == "/api/session":
            try:
                if server.actions.locking:
                    raise KeyError
                events, offset, more = server.log.read(query.get("id", ""), int(query.get("offset", "0")))
            except (KeyError, OSError, ValueError):
                self._json(404, {"error": "not_found"})
                return
            self._json(200, {"events": events, "offset": offset, "more": more})
        else:
            self._json(404, {"error": "not_found"})


# ---------------------------------------------------------------- sample data

DEMO_MACHINES = [
    {"name": "p-shop-api-4f1c", "status": "Running", "cpus": 4, "memory": 6 << 30, "disk": 80 << 30,
     "mount": "/Users/you/code/shop-api"},
    {"name": "p-website-91be", "status": "Stopped", "cpus": 4, "memory": 6 << 30, "disk": 80 << 30, "mount": None},
    {"name": "vault-base", "status": "Stopped", "cpus": 6, "memory": 12 << 30, "disk": 100 << 30, "mount": None},
]
DEMO_SETUP = {"vault": True, "keys": {name: name in ("anthropic", "openai")
                                      for name in ai_vault_actions.KEYS}, "logs": {"on": True, "keep": None},
              "protection": {name: False for name in ai_vault_actions.PROTECTIONS}}
DEMO_STEPS = {
    "fix": [("read", "Read", "src/cart/total.ts"), ("read", "Grep", "applyDiscount  in src"),
            ("command", "Bash", "npm test -- cart"), ("edit", "Edit", "src/cart/total.ts"),
            ("command", "Bash", "npm test -- cart"), ("edit", "Edit", "tests/cart.test.ts"),
            ("command", "Bash", "npm run lint"), ("command", "Bash", "git diff --stat")],
    "research": [("web", "webfetch", "https://docs.stripe.com/webhooks/signatures"),
                 ("web", "websearch", "stripe webhook replay protection"),
                 ("read", "read", "src/webhooks/stripe.ts"), ("edit", "write", "docs/webhooks.md"),
                 ("command", "bash", "npx markdownlint docs/webhooks.md")],
    "upgrade": [("read", "shell", "package.json"), ("command", "shell", "npm outdated"),
                ("command", "shell", "npm install next@latest react@latest"),
                ("edit", "apply_patch", "Update next.config.mjs\nUpdate app/layout.tsx\nAdd app/error.tsx"),
                ("command", "shell", "npm run build"), ("command", "shell", "curl -s http://localhost:3000/health")],
}


def demo_session(folder, start, minutes, steps, rounds, seed, end=True, pid=0, **fields):
    session = time.strftime("%Y%m%d-%H%M%S-", time.localtime(start / 1000)) + f"{seed:06x}"
    path = os.path.join(folder, session + ".jsonl")
    open(path, "x").close()
    agent, model, provider = fields.pop("agent"), fields.pop("model"), fields.pop("provider")
    blocked, files, status = fields.pop("blocked", ()), fields.pop("files", ()), fields.pop("status", 0)
    activity.append(path, "start", t=start, id=session, os="linux", proxy=provider is not None, pid=pid,
                    pidstart=activity.process_start(pid) if pid else None, **fields)
    if provider:
        activity.append(path, "proxy", t=start + 900, providers=[provider])
        total = rounds * len(steps)
        for i in range(total):
            # Bursts of work with pauses between them, as in a real session.
            when = start + int((i + ((i * 7 + seed) % 5) / 6 + (i // len(steps)) * 1.5) / (total + rounds * 1.5)
                               * minutes * 60000) + 4000
            kind, name, text = steps[i % len(steps)]
            activity.append(path, "tool", t=when, n=i + 1, type=kind, name=name, text=text, agent=agent)
            if end or i < total - 1:
                activity.append(path, "result", t=when + 1500 + (i * 911) % 9000, n=i + 1,
                                ok=not (kind == "command" and (i + seed) % 9 == 2))
            activity.append(path, "model", t=when + 200, provider=provider, model=model, agent=agent, status=200,
                            ms=2400 + (i * 733) % 6000, **{"in": 18000 + i * 900, "cached": 15000 + i * 800,
                                                           "out": 240 + (i * 97) % 700})
        for share, reason, method, target in blocked:
            activity.append(path, "blocked", t=start + int(minutes * 60000 * share), reason=reason,
                            method=method, path=target)
    finish = start + minutes * 60000
    for change, name in files:
        activity.append(path, "file", t=finish - 60000, change=change, path=name)
    if end:
        activity.append(path, "end", t=finish, status=status)
    return path


def make_demo(volume):
    folder = os.path.join(volume, "activity")
    os.mkdir(folder, 0o700)
    now = activity.now_ms()
    minute, day = 60000, 24 * HOUR
    shop = {"where": "vault", "vm": "p-shop-api-4f1c", "mode": "live", "dir": "/Users/you/code/shop-api"}
    site = {"where": "vault", "vm": "p-website-91be", "mode": "copy", "dir": "/Users/you/code/website"}
    claude = {"agent": "Claude Code", "model": "claude-opus-5-6", "provider": "anthropic", "cmd": "claude"}
    opencode = {"agent": "OpenCode", "model": "claude-sonnet-5-6", "provider": "anthropic", "cmd": "opencode"}
    codex = {"agent": "Codex", "model": "sample-model", "provider": "openai", "cmd": "codex"}
    fix_files = [("changed", "src/cart/total.ts"), ("changed", "tests/cart.test.ts")]
    for back in range(1, 7):
        demo_session(folder, now - back * day - 3 * HOUR, 25 + back * 6, DEMO_STEPS["fix"], 1 + back % 3, back,
                     files=fix_files, **shop, **(claude if back % 2 else opencode))
        if back % 2:
            demo_session(folder, now - back * day - 6 * HOUR, 40, DEMO_STEPS["upgrade"], 2, back + 40, **site, **codex)
    demo_session(folder, now - 5 * HOUR, 34, DEMO_STEPS["upgrade"], 3, 0x51, status=1, **site, **codex,
                 blocked=[(0.4, "route_not_allowed", "GET", "/openai/v1/files"),
                          (0.42, "route_not_allowed", "POST", "/openai/v1/files")])
    demo_session(folder, now - 4 * HOUR, 1, [], 0, 0x52, where="pull", vm=site["vm"], mode="copy", dir=site["dir"],
                 cmd="vault-pull", agent=None, model=None, provider=None,
                 files=[("changed", "next.config.mjs"), ("changed", "app/layout.tsx"), ("added", "app/error.tsx"),
                        ("changed", "package.json")])
    demo_session(folder, now - 3 * HOUR, 12, DEMO_STEPS["research"], 2, 0x53, where="tmp", mode="none",
                 dir="/Users/you/code/shop-api", **opencode)
    git = demo_session(folder, now - 2 * HOUR, 26, DEMO_STEPS["fix"], 2, 0x54, files=fix_files, end=False,
                       **shop, **opencode)
    activity.append(git, "git", t=now - 2 * HOUR + 26 * minute, files=['".git/hooks/pre-commit"'], total=1)
    activity.append(git, "end", t=now - 2 * HOUR + 26 * minute, status=0)
    live = demo_session(folder, now - 14 * minute, 14, DEMO_STEPS["fix"], 3, 0x55, end=False, pid=os.getpid(),
                        **shop, **claude)

    def keep_working():
        number = 100
        while True:
            time.sleep(4)
            kind, name, text = DEMO_STEPS["fix"][number % 8]
            activity.append(live, "tool", n=number, type=kind, name=name, text=text, agent="Claude Code")
            time.sleep(2)
            activity.append(live, "result", n=number, ok=True)
            number += 1

    threading.Thread(target=activity.quiet(keep_working), daemon=True).start()


# ---------------------------------------------------------------- start


def serve(args):
    demo_folder = None
    volume = os.environ.get("AI_VAULT_VOL") or "/Volumes/AIVault"
    lima = os.environ.get("AI_VAULT_LIMA") or os.path.join(volume, "lima")
    if args.demo:
        demo_folder = tempfile.TemporaryDirectory(prefix="vault-ui-demo.")
        volume = demo_folder.name
        make_demo(volume)
    bundle = os.environ.get("AI_VAULT_BUNDLE") or os.path.expanduser("~/.ai-vault.sparsebundle")
    server = Server(volume, lima, args.port, args.demo, bundle)
    os.chdir("/")  # do not keep the project or the vault volume busy
    print(server.url, flush=True)
    if args.background:
        # The terminal that started this goes away.
        null = os.open(os.devnull, os.O_RDWR)
        for fd in (0, 1, 2):
            os.dup2(null, fd)
        if null > 2:
            os.close(null)
    threading.Thread(target=server.stop_when_idle, daemon=True).start()
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))  # also removes the sample data
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
        server.actions.close()
        if demo_folder:
            demo_folder.cleanup()


def open_browser(url):
    """Go through a private file: other users of this Mac can see the arguments of `open`."""
    folder = tempfile.mkdtemp(prefix="vault-ui.")  # mode 0700
    page = os.path.join(folder, "open.html")
    with open(page, "w", encoding="utf-8") as handle:
        handle.write(f'<!doctype html><meta charset="utf-8"><title>vault-ui</title>'
                     f'<meta http-equiv="refresh" content="0;url={url}">')
    opened = subprocess.run(["/usr/bin/open", page], check=False).returncode == 0
    subprocess.Popen(["/bin/sh", "-c", 'sleep 30; rm -rf "$1"', "_", folder], start_new_session=True,
                     stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, cwd="/")
    return opened


def main():
    parser = argparse.ArgumentParser(prog="vault-ui", description="Control ai-vault and see which agent did what.")
    parser.add_argument("--demo", action="store_true", help="show sample data instead of your own")
    parser.add_argument("--no-open", action="store_true", help="stay in the terminal and only print the address")
    parser.add_argument("--port", type=int, default=0, help="use this port instead of a free one")
    parser.add_argument("--background", action="store_true", help=argparse.SUPPRESS)
    args = parser.parse_args()
    if args.no_open or args.background:
        serve(args)
        return 0
    command = [sys.executable, "-I", os.path.abspath(__file__), "--background", "--port", str(args.port)]
    child = subprocess.Popen(command + (["--demo"] if args.demo else []), stdin=subprocess.DEVNULL,
                             stdout=subprocess.PIPE, start_new_session=True, text=True)
    url = child.stdout.readline().strip()
    if not url:
        print("The dashboard did not start.", file=sys.stderr)
        return 1
    if not open_browser(url):
        print("Open this address in your browser:")
    print(url)
    print("It stops by itself 15 minutes after you lock the vault and close the page.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
