#!/usr/bin/env python3
"""The buttons of the dashboard: a real encrypted test vault, fake macOS windows and a fake Lima."""

import http.client
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import time

ROOT = Path(__file__).resolve().parent.parent
sys.dont_write_bytecode = True
sys.path.insert(0, str(ROOT / "bin"))
import ai_vault_actions as actions  # noqa: E402

SECRET = "a passphrase with 'quotes' $HOME é"
OPEN_TERMINAL = "opened"


def program(path, text):
    path.write_text(text)
    path.chmod(0o755)
    return str(path)


def load_ui():
    spec = importlib.util.spec_from_file_location("vault_ui", ROOT / "bin/ai-vault-ui.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class Desk:
    """Answers the macOS windows from a list, and notes what they asked."""

    def __init__(self, folder):
        self.folder = folder
        self.answers = folder / "answers"
        self.asked = folder / "asked"
        self.asked.write_text("")
        actions.OSASCRIPT = program(folder / "osascript", f"""#!/usr/bin/python3 -I
import json, sys, time
with open({str(self.asked)!r}, "a") as f: f.write(json.dumps(sys.argv[3:]) + "\\n")
with open({str(self.answers)!r}) as f: answers = json.load(f)
answer = answers.pop(0)
with open({str(self.answers)!r}, "w") as f: json.dump(answers, f)
if answer == "wait": time.sleep(30)
if answer is None: sys.exit("execution error: User canceled. (-128)")
print(answer)
""")
        actions.OPEN = program(folder / "open", f"#!/bin/sh\ncp \"$1\" '{folder}/{OPEN_TERMINAL}'\n")

    def answer(self, *answers):
        self.answers.write_text(json.dumps(answers))

    def questions(self):
        lines = [json.loads(line) for line in self.asked.read_text().splitlines()]
        self.asked.write_text("")
        return lines


def press(buttons, name, target="", state="done"):
    buttons.start(name, target)
    deadline = time.monotonic() + 60
    while buttons.busy:
        assert time.monotonic() < deadline, buttons.view()
        time.sleep(0.02)
    job = buttons.view()
    assert job["state"] == state, job
    assert SECRET not in json.dumps(job, ensure_ascii=False), "the passphrase is in the job"
    return job


def check_vault(desk, folder):
    volume = f"/Volumes/AVTest{os.getpid()}"
    bundle = folder / "test.sparsebundle"
    os.environ["AI_VAULT_SIZE"] = "200m"
    buttons = actions.Actions(volume, volume + "/lima", str(bundle), lambda: [])
    seen = []
    watching = threading.Event()

    def watch():  # every process argument on this Mac while the vault is made
        while not watching.wait(0.01):
            seen.append(subprocess.run(["/bin/ps", "-axww", "-o", "args="], stdout=subprocess.PIPE, check=False).stdout)

    threading.Thread(target=watch, daemon=True).start()
    try:
        desk.answer()
        assert "Create your vault first" in press(buttons, "unlock", state="failed")["message"]
        desk.answer(None)
        press(buttons, "create", state="cancelled")
        assert not bundle.exists()
        desk.questions()
        # Too short, then two different ones, then right.
        desk.answer("short", SECRET, SECRET + "x", SECRET, SECRET)
        press(buttons, "create")
        questions = desk.questions()
        assert len(questions) == 5 and "at least 12" in questions[1][0] and "different" in questions[3][0], questions
        assert os.path.isdir(volume) and buttons.setup()["vault"]
        info = subprocess.run(["/usr/bin/hdiutil", "isencrypted", str(bundle)], stdout=subprocess.PIPE,
                              stderr=subprocess.STDOUT, text=True, check=False).stdout
        assert "encrypted: YES" in info, info
        Path(volume, "keep").write_text("mine")
        desk.answer()
        assert "already have a vault" in press(buttons, "create", state="failed")["message"]
        press(buttons, "lock")
        assert not os.path.isdir(volume) and not buttons.locking
        desk.answer("not the passphrase", SECRET)
        press(buttons, "unlock")
        assert "not correct" in desk.questions()[1][0]
        assert Path(volume, "keep").read_text() == "mine"
        press(buttons, "lock")
    finally:
        watching.set()
        if os.path.isdir(volume):
            subprocess.run([actions.DISKUTIL, "eject", volume], stdout=subprocess.DEVNULL, check=False)
        del os.environ["AI_VAULT_SIZE"]
    assert len(seen) > 5 and not any(SECRET.encode() in line for line in seen), "the passphrase is a process argument"


def check_machines(desk, folder):
    volume = folder / "volume"
    volume.mkdir()
    machines = [{"name": "p-one", "status": "Running"}, {"name": "vault-base", "status": "Stopped"}]
    buttons = actions.Actions(str(volume), str(volume / "lima"), str(folder / "none"), lambda: machines)
    ran = []
    result = {"code": 0}

    def run(command, secret=None, show=True):
        ran.append((command, secret))
        return result["code"], ""

    buttons._run = run
    words = lambda: ran.pop()[0][5:]  # noqa: E731
    for bad in ("p-two", "", "--all", "p-one; id", "../p-one"):
        assert "does not exist" in press(buttons, "stop", bad, state="failed")["message"]
        assert "does not exist" in press(buttons, "delete", bad, state="failed")["message"]
    assert not ran
    press(buttons, "stop", "p-one")
    assert words() == ["vault-stop", "p-one"]
    press(buttons, "stop-all")
    assert words() == ["vault-stop", "--all"]
    # Only a broken machine can be repaired, after a question. It also keeps the vault open.
    assert "not broken" in press(buttons, "repair", "p-one", state="failed")["message"]
    assert "does not exist" in press(buttons, "repair", "--all", state="failed")["message"]
    machines[0]["status"] = "Broken"
    assert "Repair p-one first" in press(buttons, "lock", state="failed")["message"]
    desk.questions()
    desk.answer(None)
    press(buttons, "repair", "p-one", state="cancelled")
    assert not ran and "force-stops" in desk.questions()[0][0]
    desk.answer("")
    press(buttons, "repair", "p-one")
    assert words() == ["vault-repair", "p-one"]
    machines[0]["status"] = "Running"
    desk.questions()
    desk.answer(None)
    press(buttons, "delete", "p-one", state="cancelled")
    assert not ran and "cannot be undone" in desk.questions()[0][0]
    press(buttons, "delete", "vault-base", state="failed")
    assert not ran and not desk.questions()
    desk.answer("")
    press(buttons, "delete", "p-one")
    assert words() == ["vault-rm", "p-one"]
    desk.answer(None)
    press(buttons, "lock", state="cancelled")  # p-one is still running
    desk.answer(None)
    press(buttons, "setup-vm", state="cancelled")  # the base exists: ask before replacing it
    assert not ran
    press(buttons, "upgrade")
    assert words() == ["vault-upgrade"]
    # A setup that fails half-way does not leave a base machine that looks ready.
    machines[:] = []

    def broken(command, secret=None, show=True):
        ran.append((command, secret))
        if command[5] == "vault-init-base":
            machines.append({"name": "vault-base", "status": "Running"})
            return 1, ""
        return 0, ""

    buttons._run = broken
    press(buttons, "setup-vm", state="failed")
    assert [c[0][5:] for c in ran] == [["vault-init-base"], ["vault-rm", "--force", "vault-base"]]
    ran.clear()
    # API keys reach the tool through stdin only.
    buttons._run = run
    desk.answer(" sk-test-0123456789 ")
    press(buttons, "key-set", "anthropic")
    command, secret = ran.pop()
    assert command[1:] == ["keys", "set", "anthropic"] and secret == "sk-test-0123456789\n"
    press(buttons, "key-set", "anthropic; id", state="failed")
    desk.answer(None)
    press(buttons, "key-remove", "openai", state="cancelled")
    assert not ran


def check_terminal(desk, folder):
    volume = folder / "volume"
    project = folder / "it's $(touch hacked) \"x\""
    project.mkdir()
    machines = [{"name": "vault-base", "status": "Stopped"}]
    buttons = actions.Actions(str(volume), str(volume / "lima"), str(folder / "none"), lambda: machines)

    def script():
        return (folder / OPEN_TERMINAL).read_text()

    desk.answer(str(project) + "/")
    press(buttons, "terminal", "opencode")
    # Run the real file with a stand-in for the command.
    text = script()
    assert "\noc\n" in text and SECRET not in text
    trial = program(folder / "trial.command", text.replace("\noc\n", "\npwd -P\n"))
    output = subprocess.run(["/bin/zsh", "-f", trial], stdout=subprocess.PIPE, text=True, check=True, cwd=folder).stdout
    assert output.splitlines()[0] == str(project.resolve()), output
    assert not (folder / "hacked").exists() and not (project / "hacked").exists()
    private = Path(buttons._scripts.name)
    assert private.stat().st_mode & 0o77 == 0
    desk.answer(str(project), "Bad Name;id", "worker-2")
    press(buttons, "terminal", "second")
    assert "\noc --name worker-2\n" in script()
    desk.answer(str(project), "owner/..", "owner/$(id)", "owner/repo.js")
    press(buttons, "terminal", "github")
    assert "\noc --github owner/repo.js\n" in script()
    desk.answer(str(project))
    assert "no pulled changes" in press(buttons, "terminal", "pull-apply", state="failed")["message"]
    (project / ".vault-pull-abc").mkdir()
    desk.answer(str(project), "")
    press(buttons, "terminal", "pull-apply")
    line = next(line for line in script().splitlines() if line.startswith("vault-pull --apply "))
    assert actions.shlex.split(line)[2] == str(project / ".vault-pull-abc")
    press(buttons, "terminal", "oc; id", state="failed")
    press(buttons, "terminal", "macos", state="failed")
    machines[:] = []
    press(buttons, "terminal", "opencode", state="failed")
    press(buttons, "terminal", "tmp")  # needs no vault
    assert "\nai-tmp\n" in script()
    buttons.close()
    assert not private.exists()
    # Every command exists.
    names = {command[0].split()[0] for command in actions.TERMINAL.values()}
    subprocess.run(["/bin/zsh", "-fc", 'source "$1"; shift; for n; do (( $+functions[$n] )) || exit 1; done', "_",
                    str(ROOT / "shell/ai-sandbox.zsh"), *names], check=True)
    # Every button on the page is known here, and the other way round.
    page = (ROOT / "ui/app.js").read_text()
    for name in actions.TERMINAL:
        assert f'["{name}", "' in page, name
    for name in buttons._actions:
        assert f'"{name}"' in page, name


def check_requests(desk, folder):
    ui = load_ui()
    volume = folder / "volume"
    server = ui.Server(str(volume), str(volume / "lima"), 0, False, str(folder / "none"))
    server.actions._saved_keys = lambda: {name: False for name in actions.KEYS}
    threading.Thread(target=server.serve_forever, daemon=True).start()
    origin = f"http://127.0.0.1:{server.server_port}"
    good = {"X-Vault-Key": server.key, "Origin": origin, "Content-Type": "application/json"}

    def post(body, path="/api/action", **changes):
        headers = {**good, **{k.replace("_", "-"): v for k, v in changes.items()}}
        c = http.client.HTTPConnection("127.0.0.1", server.server_port, timeout=10)
        c.request("POST", path, body if isinstance(body, (str, bytes)) else json.dumps(body),
                  {k: v for k, v in headers.items() if v is not None})
        answer = c.getresponse()
        assert answer.getheader("Access-Control-Allow-Origin") is None
        return answer.status, answer.read()

    unlock = {"action": "unlock"}
    try:
        for other in (None, "null", "https://evil.example", "http://127.0.0.1:1", origin + ".evil.example"):
            assert post(unlock, Origin=other)[0] == 403, other
        assert post(unlock, Host="evil.example")[0] == 403
        assert post(unlock, X_Vault_Key="x")[0] == 401 and post(unlock, X_Vault_Key=None)[0] == 401
        assert post(unlock, "/api/state")[0] == 404
        for bad in ("", "{", "[]", "1", "{}", {"action": 1}, {"action": "stop", "target": ["x"]}, b"\xff", "[" * 900,
                    {"action": "unlock", "target": "x" * 1000}):
            assert post(bad)[0] == 400, bad
        assert post({"action": "rm -rf"})[0] == 409 and post({"action": "_shell", "target": "id"})[0] == 409
        assert server.actions.job is None
        # One at a time, and Cancel closes the window.
        desk.answer("wait")
        assert post({"action": "key-set", "target": "openai"})[0] == 202
        deadline = time.monotonic() + 10
        while not server.actions._window:
            assert time.monotonic() < deadline
            time.sleep(0.01)
        assert post(unlock)[0] == 409
        assert post({"action": "cancel"})[0] == 202
        while server.actions.busy:
            assert time.monotonic() < deadline
            time.sleep(0.01)
        assert server.state()["job"]["state"] == "cancelled"
        server.demo = True
        assert post(unlock)[0] == 403 and server.state()["job"] is None
    finally:
        server.shutdown()
        server.server_close()


with tempfile.TemporaryDirectory(prefix="ai-actions.") as name:
    place = Path(name).resolve()
    desk = Desk(place)
    check_vault(desk, place)
    check_machines(desk, place)
    check_terminal(desk, place)
    check_requests(desk, place)
print("Buttons OK")
