#!/usr/bin/env python3
"""The activity log and vault-ui: every answer format, secrets, floods, changed files and page access."""
import gzip
import http.client
import http.server
import importlib.util
import json
import os
from pathlib import Path
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time

ROOT = Path(__file__).resolve().parents[1]
sys.dont_write_bytecode = True
sys.path.insert(0, str(ROOT / "bin"))
import ai_vault_activity as activity  # noqa: E402

CAP = "ai_cap_" + "0123456789abcdef" * 3
KEY = "REAL-provider-key-123456"
answers = {}
offered = []


def sse(*events):
    return b"".join(b"event: x\ndata: " + json.dumps(e).encode() + b"\n\n" for e in events) + b"data: [DONE]\n\n"


ANTHROPIC = sse(
    {"type": "message_start", "message": {"model": "claude-x", "usage": {
        "input_tokens": 10, "cache_read_input_tokens": 90, "output_tokens": 1}}},
    {"type": "content_block_start", "index": 0, "content_block": {"type": "text", "text": ""}},
    {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": "PRIVATE-ANSWER"}},
    {"type": "content_block_start", "index": 1, "content_block": {"type": "tool_use", "id": "a1", "name": "Bash", "input": {}}},
    {"type": "content_block_delta", "index": 1, "delta": {"type": "input_json_delta", "partial_json": '{"command":"npm '}},
    {"type": "content_block_delta", "index": 1, "delta": {"type": "input_json_delta", "partial_json": 'test"}'}},
    {"type": "content_block_stop", "index": 1},
    {"type": "content_block_start", "index": 2, "content_block": {"type": "tool_use", "id": "a2", "name": "Write",
     "input": {"file_path": "/workspace/a.txt", "content": "PRIVATE-CONTENT"}}},
    {"type": "content_block_stop", "index": 2},
    {"type": "message_delta", "usage": {"output_tokens": 25}})
RESPONSES = sse(
    {"type": "response.output_item.done", "item": {"type": "function_call", "call_id": "r1", "name": "shell",
     "arguments": json.dumps({"command": ["bash", "-lc", "ls -la"]})}},
    {"type": "response.output_item.done", "item": {"type": "custom_tool_call", "call_id": "r2", "name": "apply_patch",
     "input": "*** Begin Patch\n*** Update File: src/x.py\n+PRIVATE-CONTENT\n*** Add File: y.py\n*** End Patch"}},
    {"type": "response.completed", "response": {"model": "gpt-x", "usage": {
        "input_tokens": 50, "output_tokens": 5, "input_tokens_details": {"cached_tokens": 40}}}})
CHAT = sse(
    {"model": "chat-x", "choices": [{"index": 0, "delta": {"tool_calls": [
        {"index": 0, "id": "c1", "function": {"name": "webfetch", "arguments": '{"url":'}}]}}]},
    {"choices": [{"index": 0, "delta": {"tool_calls": [{"index": 0, "function": {"arguments": '"https://example.com/"}'}}]}}]},
    {"choices": [], "usage": {"prompt_tokens": 7, "completion_tokens": 3}})
GEMINI = json.dumps([{"modelVersion": "gemini-x", "candidates": [{"content": {"parts": [
    {"functionCall": {"name": "read_file", "args": {"absolute_path": "/workspace/b"}}}]}}],
    "usageMetadata": {"promptTokenCount": 4, "candidatesTokenCount": 2, "thoughtsTokenCount": 1}}]).encode()


class Upstream(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        self.rfile.read(int(self.headers.get("Content-Length", 0)))
        offered.append(self.headers.get("Accept-Encoding"))
        content_type, body = answers[self.path.split("?")[0]]
        self.send_response(200)
        self.send_header("Content-Type", content_type)
        if "gzip" in (self.headers.get("Accept-Encoding") or ""):
            body = gzip.compress(body)
            self.send_header("Content-Encoding", "gzip")
        self.end_headers()
        for i in range(0, len(body), 17):  # break lines and characters in odd places
            self.wfile.write(body[i:i + 17])
            self.wfile.flush()
        self.close_connection = True


def events(path, kind=None):
    found = [json.loads(line) for line in Path(path).read_text().splitlines()]
    return [e for e in found if kind is None or e["k"] == kind]


def start(volume, *args, folder="/tmp"):
    return subprocess.run(
        [sys.executable, "-I", str(ROOT / "bin/ai_vault_activity.py"), "start", "--dir", str(folder), *args],
        env={**os.environ, "AI_VAULT_VOL": str(volume)}, stdout=subprocess.PIPE, text=True, check=True).stdout.strip()


def finish(path, *args, text=""):
    subprocess.run([sys.executable, "-I", str(ROOT / "bin/ai_vault_activity.py"), "end", path, *args], input=text,
                   text=True, check=True)


def check_text():
    for text, secret in (
        ("curl -H 'Authorization: Bearer abcdefgh12345678' https://x", "abcdefgh12345678"),
        ("export OPENAI_API_KEY=sk-abcdefghijklmnop1234", "sk-abcdefghijklmnop1234"),
        ("git clone https://user:hunter22@example.com/r", "hunter22"),
        ("mysql --password=hunter22x", "hunter22x"), ("tool --token hunter22x", "hunter22x"),
        ('DB_PASSWORD="two words" run', "two words"),
        ("echo ghp_abcdefghijklmnopqrstuvwx", "ghp_abcdefghijklmnopqrstuvwx"), (f"echo {KEY}", KEY),
    ):
        assert secret not in activity.clean(text, [KEY]), activity.clean(text, [KEY])
    assert activity.clean("npm test -- token-parser") == "npm test -- token-parser"
    shown = activity.clean("a\x1b[2J\u202eb\ud800")
    assert shown == "a\\u001b[2J\\u202eb\\ud800", shown
    assert len(activity.clean("x" * 10**6)) == activity.MAX_TEXT
    began = time.monotonic()
    for hostile in ("password" * 5000, "a" * 50000, "://" * 20000, "token=" * 9000):
        activity.clean(hostile)
    assert time.monotonic() - began < 1, "slow pattern"


def check_proxy(volume, upstream):
    log = start(volume, "--where", "vault", "--vm", "p-x", "--mode", "none", "--proxy", "1", "--", "claude", "--token", KEY)
    services = Path(volume) / "services.json"
    services.write_text(json.dumps({"tickets": {"url": "https://example.com/api", "allow": ["POST /items/*"]}}))
    base = f"http://127.0.0.1:{upstream.server_port}"
    names = {"anthropic": "ANTHROPIC", "openai": "OPENAI", "openrouter": "OPENROUTER", "gemini": "GEMINI"}
    command = [sys.executable, str(ROOT / "bin/ai-proxy"), "--activity-file", log, "--service", "tickets"]
    for name in (*names, "tickets"):
        command += ["--upstream-override", f"{name}={base}"]
    proxy = subprocess.Popen(
        command, stdout=subprocess.PIPE, text=True, env={
            **os.environ, "USER": "", "AI_PROXY_CAP_TOKEN": CAP, "AI_VAULT_SERVICES": str(services),
            "AI_PROXY_KEY_AI_VAULT_SERVICE_TICKETS": KEY, **{f"AI_PROXY_KEY_{n}_API_KEY": KEY for n in names.values()}})
    try:
        port = json.loads(proxy.stdout.readline())["port"]

        def post(path, body, encoding="gzip, br", agent="claude-cli/2.0", token=CAP):
            c = http.client.HTTPConnection("127.0.0.1", port, timeout=10)
            c.request("POST", path, json.dumps(body), {
                "x-api-key": token, "User-Agent": agent, **({"Accept-Encoding": encoding} if encoding else {})})
            r = c.getresponse()
            data = r.read()
            c.close()
            return r.status, gzip.decompress(data) if r.getheader("Content-Encoding") == "gzip" else data

        for path, kind, body in (("/v1/messages", "text/event-stream", ANTHROPIC),
                                 ("/v1/responses", "text/event-stream; charset=utf-8", RESPONSES),
                                 ("/api/v1/chat/completions", "text/event-stream", CHAT),
                                 ("/v1beta/models/g:streamGenerateContent", "application/json", GEMINI),
                                 ("/items/7", "application/json", b"{}")):
            answers[path if path != "/items/7" else "/api/items/7"] = (kind, body)
        for encoding in ("gzip, br", None):
            assert post("/anthropic/v1/messages", {"model": "m", "messages": [
                {"role": "user", "content": "PRIVATE-PROMPT"}]}, encoding) == (200, ANTHROPIC)
        assert offered[0] == "gzip", offered
        assert post("/openai/v1/responses", {"input": []}, "br", "codex_cli_rs/1")[1] == RESPONSES
        assert offered[2] == "identity", offered
        assert post("/openrouter/v1/chat/completions", {}, agent="opencode/1")[1] == CHAT
        assert post("/gemini/v1beta/models/g:streamGenerateContent", {})[1] == GEMINI
        assert post("/tickets/items/7", {"text": "PRIVATE-PROMPT"})[0] == 200

        # Results: each is counted once, also when the conversation is sent again. Made-up results are ignored.
        history = {"messages": [{"role": "assistant", "content": []}, {"role": "user", "content": [
            {"type": "tool_result", "tool_use_id": "a1", "is_error": True, "content": "PRIVATE-OUTPUT"},
            {"type": "tool_result", "tool_use_id": "a2"}, {"type": "tool_result", "tool_use_id": "made-up"}]}]}
        post("/anthropic/v1/messages", history)
        # Broken or strange requests must reach the provider as before.
        for odd in ([], "text", {"messages": 5}, {"messages": [None, {"content": 3}], "input": [1]}):
            assert post("/anthropic/v1/messages", odd)[0] == 200, odd

        assert post("/anthropic/v1/files?key=PRIVATE", {})[0] == 403
        assert post("/anthropic/v1/messages", {}, token="wrong")[0] == 401
        for _ in range(activity.MAX_EVENTS["blocked"] + 30):
            post("/nothing/here", {})
        post("/anthropic/v1/messages", {})
    finally:
        proxy.send_signal(signal.SIGTERM)
        proxy.wait(timeout=5)
    finish(log, "--status", "3")

    text = Path(log).read_text()
    for private in ("PRIVATE", KEY, CAP):
        assert private not in text, private
    assert oct(os.stat(log).st_mode & 0o777) == "0o600"
    tools = events(log, "tool")
    found = [(e["type"], e["name"], e["text"], e.get("agent")) for e in tools]
    bash, write = ("command", "Bash", "npm test", "Claude Code"), ("edit", "Write", "/workspace/a.txt", "Claude Code")
    assert found[:4] == [bash, write, bash, write], found
    assert found[4:8] == [("command", "shell", "ls -la", "Codex"),
                          ("edit", "apply_patch", "Update src/x.py\nAdd y.py", "Codex"),
                          ("web", "webfetch", "https://example.com/", "OpenCode"),
                          ("read", "read_file", "/workspace/b", "Claude Code")], found
    assert [(e["n"], e["ok"]) for e in events(log, "result")][:2] == [(3, False), (4, True)]
    models = events(log, "model")
    assert (models[0]["model"], models[0]["in"], models[0]["cached"], models[0]["out"]) == ("claude-x", 100, 90, 25)
    assert (models[2]["model"], models[2]["in"], models[2]["cached"], models[2]["out"]) == ("gpt-x", 50, 40, 5)
    assert (models[3]["in"], models[3]["out"], models[4]["in"], models[4]["out"]) == (7, 3, 4, 3)
    assert not any("unread" in m for m in models)
    assert [(e["service"], e["path"], e["status"]) for e in events(log, "api")] == [("tickets", "/items/7", 200)]
    blocked = events(log, "blocked")
    assert [b["path"] for b in blocked[:2]] == ["/anthropic/v1/files", "/anthropic/v1/messages"]
    assert blocked[1]["reason"] == "unauthorized" and len(blocked) == activity.MAX_EVENTS["blocked"]
    assert events(log, "limit")[-1]["missing"] == 32, events(log, "limit")
    assert events(log)[-1] == {**events(log)[-1], "k": "end", "status": 3}
    return log


def check_ollama(volume, upstream):
    log = start(volume, "--where", "vault", "--mode", "none", "--proxy", "1", "--", "opencode")
    proxy = subprocess.Popen(
        [sys.executable, str(ROOT / "bin/ai-proxy"), "--activity-file", log, "--upstream-override",
         f"ollama=http://127.0.0.1:{upstream.server_port}"], stdout=subprocess.PIPE, text=True,
        env={**os.environ, "USER": "", "AI_PROXY_CAP_TOKEN": CAP, "AI_PROXY_KEY_OLLAMA_API_KEY": KEY})
    try:
        port = json.loads(proxy.stdout.readline())["port"]

        def post(path):
            c = http.client.HTTPConnection("127.0.0.1", port, timeout=10)
            c.request("POST", path, "{}", {"Authorization": f"Bearer {CAP}", "User-Agent": "opencode/1"})
            r = c.getresponse()
            return r.status, r.read()

        answers["/v1/chat/completions"] = ("text/event-stream", CHAT)
        for name, body in (("chat/completions", CHAT), ("messages", ANTHROPIC), ("responses", RESPONSES)):
            assert post("/ollama/v1/" + name) == (200, body), name
        for path in ("/ollama/api/pull", "/ollama/api/chat", "/ollama/v1/files"):
            assert post(path)[0] == 403, path
    finally:
        proxy.send_signal(signal.SIGTERM)
        proxy.wait(timeout=5)
    recorded = events(log)
    assert [e["provider"] for e in recorded if e["k"] == "model"] == ["ollama"] * 3, recorded
    assert [e["text"] for e in recorded if e["k"] == "tool"][0] == "https://example.com/", recorded
    assert len([e for e in recorded if e["k"] == "blocked"]) == 3 and KEY not in Path(log).read_text()
    finish(log, "--status", "0")
    os.unlink(log)


def check_log_failure(upstream):
    """No log, no problem: the session must work the same."""
    proxy = subprocess.Popen(
        [sys.executable, str(ROOT / "bin/ai-proxy"), "--activity-file", "/nonexistent/log", "--upstream-override",
         f"anthropic=http://127.0.0.1:{upstream.server_port}"], stdout=subprocess.PIPE, text=True,
        env={**os.environ, "USER": "", "AI_PROXY_CAP_TOKEN": CAP, "AI_PROXY_KEY_ANTHROPIC_API_KEY": KEY})
    try:
        c = http.client.HTTPConnection("127.0.0.1", json.loads(proxy.stdout.readline())["port"], timeout=10)
        c.request("POST", "/anthropic/v1/messages", "{}", {"x-api-key": CAP})
        assert c.getresponse().read() == ANTHROPIC
    finally:
        proxy.terminate()
        proxy.wait(timeout=5)


def check_answers():
    """Hostile or broken answers are never an error and never use much memory."""
    log = Path(tempfile.mkdtemp()) / "log"
    log.touch()
    for headers, chunks in (
        ({"Content-Type": "text/event-stream"}, [b"data: {\"a\n", b"data: [[[[\n", b"data: 5\n", b"\xff\xfe\n"]),
        ({"Content-Type": "text/event-stream"}, [b"data: " + b"[" * 200000 + b"\n"]),
        ({"Content-Type": "text/event-stream"}, [b"x" * 1024 * 1024] * 20 + [b"\n"]),
        ({"Content-Type": "application/json"}, [b"x" * 1024 * 1024] * 20),
        ({"Content-Type": "application/json", "Content-Encoding": "gzip"}, [gzip.compress(b"0" * 200 * 1024 * 1024)]),
        ({"Content-Type": "application/json", "Content-Encoding": "gzip"}, [b"not gzip"]),
        ({"Content-Type": "application/json", "Content-Encoding": "br"}, [b"??"]),
        ({"Content-Type": "application/json"}, [b'{"choices":[{"message":{"tool_calls":[{"function":5}]}}]}']),
        ({"Content-Type": "application/json"}, [b'{"type":"message","model":7,"content":[3],"usage":{"input_tokens":"x"}}']),
    ):
        exchange = activity.Recorder(str(log)).exchange("anthropic", {}, b"{")
        exchange.response(200, headers)
        for chunk in chunks:
            exchange.feed(chunk)
            assert len(exchange._buffer) <= activity.MAX_PARSE_BYTES + 1024 * 1024
        exchange.finish()
    assert len(events(log, "model")) == 9
    assert sum("unread" in e for e in events(log, "model")) == 5
    log.unlink()


def check_files(volume):
    folder = Path(tempfile.mkdtemp())
    (folder / "node_modules").mkdir()
    for name in ("keep", "edit", "gone", "sneaky"):
        (folder / name).write_text("same")
    log = start(volume, "--where", "vault", "--mode", "live", folder=folder)
    dates = os.stat(folder / "sneaky")
    time.sleep(0.02)
    (folder / "edit").write_text("longer text")
    (folder / "gone").unlink()
    (folder / "sub").mkdir()
    (folder / "sub/new\x1b[2J").write_text("x")
    (folder / "node_modules/skipped").write_text("x")
    (folder / "sneaky").write_text("evil")
    os.utime(folder / "sneaky", ns=(dates.st_atime_ns, dates.st_mtime_ns))
    os.utime(folder / "edit", (0, 0))  # a false date stays inside the session
    finish(log)
    found = events(log, "file")
    assert {(e["change"], e["path"]) for e in found} == {
        ("changed", "edit"), ("deleted", "gone"), ("added", "sub/new\\u001b[2J"), ("touched", "sneaky")}, found
    begin, end = events(log, "start")[0]["t"], events(log, "end")[0]["t"]
    assert all(begin <= e["t"] <= end for e in found)
    assert not Path(log + ".files").exists()

    log = start(volume, "--where", "pull", "--mode", "copy", "--", "vault-pull")
    finish(log, "--itemized", text=">f+++++++++ new file\n>f.st...... src/a\n>f.st...... src/a\ncd+++++++++ dir/\n"
                                    "*deleting   old\n*deleting   olddir/\ncL+++++++++ link -> x\n.d..t...... ./\n\n")
    assert [(e["change"], e["path"]) for e in events(log, "file")] == [
        ("added", "new file"), ("changed", "src/a"), ("deleted", "old"), ("added", "link -> x")]


def check_page(volume, recorded):
    page = subprocess.Popen([sys.executable, "-I", str(ROOT / "bin/ai-vault-ui.py"), "--no-open"], stdout=subprocess.PIPE,
                            text=True, cwd=volume, env={**os.environ, "AI_VAULT_VOL": str(volume), "AI_VAULT_LIMA": str(volume / "lima"),
                                 "PATH": "/usr/bin:/bin"})
    try:
        address, key = page.stdout.readline().strip().split("/#key=")
        port = int(address.rsplit(":", 1)[1])

        def get(path, method="GET", **headers):
            c = http.client.HTTPConnection("127.0.0.1", port, timeout=10)
            c.request(method, path, headers={k.replace("_", "-"): v for k, v in headers.items()})
            r = c.getresponse()
            return r.status, r.read(), r

        status, body, answer = get("/")
        assert status == 200 and key.encode() not in body
        assert "default-src 'none'" in answer.getheader("Content-Security-Policy")
        assert answer.getheader("Access-Control-Allow-Origin") is None
        status, body, answer = get("/icon.svg")
        assert status == 200 and body.startswith(b"<svg") and answer.getheader("Content-Type") == "image/svg+xml"
        assert get("/api/state")[0] == 401 and get("/api/state", X_Vault_Key="x")[0] == 401
        assert get("/api/state", X_Vault_Key=key, Host=f"evil.example:{port}")[0] == 403  # DNS rebinding
        assert get("/", Host="evil.example")[0] == 403
        assert get("/api/action", "POST", X_Vault_Key=key)[0] == 403  # no Origin: see verify-actions.py
        for path in ("/../bin/ai-proxy", "/%2e%2e/README.md", "/style.css/../app.py"):
            assert get(path, X_Vault_Key=key)[0] == 404, path
        session = Path(recorded).stem
        for bad in ("../services", "..%2fservices", "x", session + "%00", session + "%0a", "20200101-000000-aaaaaa"):
            assert get(f"/api/session?id={bad}", X_Vault_Key=key)[0] == 404, bad
        os.symlink(volume / "services.json", volume / "activity/20200101-000000-bbbbbb.jsonl")
        assert get("/api/session?id=20200101-000000-bbbbbb", X_Vault_Key=key)[0] == 404
        with socket.socket() as s:
            s.settimeout(1)
            lan = socket.gethostbyname(socket.gethostname())
            assert lan.startswith("127.") or s.connect_ex((lan, port)) != 0, "reachable from the network"

        state = json.loads(get("/api/state", X_Vault_Key=key)[1])
        summary = next(s for s in state["sessions"] if s["id"] == session)
        assert summary["state"] == "ended" and summary["status"] == 3 and not state["locked"]
        assert summary["counts"]["blocked"] == activity.MAX_EVENTS["blocked"] + 32, summary["counts"]
        assert summary["agents"] == ["Claude Code", "Codex", "OpenCode"] and not state["machines"]  # None without Lima
        assert sum(sum(h.values()) for h in summary["hours"].values()) == sum(
            summary["counts"].get(k, 0) for k in ("command", "edit", "read", "web"))
        loaded, offset, more = [], 0, True
        while more:
            part = json.loads(get(f"/api/session?id={session}&offset={offset}", X_Vault_Key=key)[1])
            loaded, offset, more = loaded + part["events"], part["offset"], part["more"]
        assert loaded == events(recorded)

        # Running, then the terminal is gone.
        shell = subprocess.Popen(["/bin/sleep", "60"])
        live = Path(start(volume, "--where", "vault", "--mode", "none", "--pid", str(shell.pid))).stem

        def state_of(name):
            found = json.loads(get("/api/state", X_Vault_Key=key)[1])
            return next(s["state"] for s in found["sessions"] if s["id"] == name)

        assert state_of(live) == "running"
        shell.kill()
        shell.wait()
        assert state_of(live) == "interrupted"

        # A locked vault shows nothing, and the page never keeps it from being locked.
        held = subprocess.run(["/usr/sbin/lsof", "-a", "-p", str(page.pid), "+D", str(volume)], stdout=subprocess.PIPE,
                              stderr=subprocess.DEVNULL, text=True, check=False).stdout
        assert not held, held
        hidden = volume.with_name(volume.name + "-ejected")
        volume.rename(hidden)
        state = json.loads(get("/api/state", X_Vault_Key=key)[1])
        assert state["locked"] and state["sessions"] == [] and state["machines"] == []
        assert get(f"/api/session?id={session}", X_Vault_Key=key)[0] == 404
        hidden.rename(volume)
        assert not json.loads(get("/api/state", X_Vault_Key=key)[1])["locked"]
    finally:
        page.terminate()
        page.wait(timeout=5)


def check_sources():
    script = (ROOT / "ui/app.js").read_text()
    for unsafe in ("innerHTML", "outerHTML", "insertAdjacentHTML", "document.write", "eval(", "http://", "https://"):
        assert unsafe not in script.replace("http://www.w3.org/2000/svg", ""), unsafe
    spec = importlib.util.spec_from_file_location("vault_ui", ROOT / "bin/ai-vault-ui.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    with tempfile.TemporaryDirectory() as folder:
        module.make_demo(folder)
        sessions = module.Log(Path(folder) / "activity").sessions()
        assert len(sessions) == 14 and sessions[0]["state"] == "running", len(sessions)


def check_idle(folder):
    """The dashboard stays on while the vault is open, and stops some time after it was locked."""
    spec = importlib.util.spec_from_file_location("vault_ui", ROOT / "bin/ai-vault-ui.py")
    ui = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(ui)
    ui.IDLE_SECONDS, ui.IDLE_CHECK_SECONDS = 0.5, 0.05
    volume = folder / "idle"
    volume.mkdir()

    def start(demo=False):
        server = ui.Server(str(volume), str(volume / "lima"), demo=demo)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        threading.Thread(target=server.stop_when_idle, daemon=True).start()
        return server, thread

    server, thread = start()
    sample, sample_thread = start(demo=True)
    thread.join(1.5)
    assert thread.is_alive(), "stopped while the vault was open"
    sample_thread.join(5)
    assert not sample_thread.is_alive(), "sample data has no vault to wait for"
    volume.rmdir()
    thread.join(0.2)
    assert thread.is_alive(), "stopped at once after the vault was locked"
    thread.join(5)
    assert not thread.is_alive(), "still running long after the vault was locked"
    for one in (server, sample):
        one.server_close()
        one.actions.close()


mock = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Upstream)
threading.Thread(target=mock.serve_forever, daemon=True).start()
with tempfile.TemporaryDirectory() as temporary:
    vault = Path(temporary).resolve() / "vault"
    vault.mkdir()
    check_text()
    check_answers()
    recorded = check_proxy(vault, mock)
    check_ollama(vault, mock)
    check_log_failure(mock)
    check_files(vault)
    check_page(vault, recorded)
    check_idle(Path(temporary).resolve())
    check_sources()
mock.shutdown()
print("PASS: agent actions are recorded without secrets or contents; the dashboard is private")
