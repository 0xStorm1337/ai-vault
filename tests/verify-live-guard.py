#!/usr/bin/env python3
"""The live-mount guard with real Git repositories, and the saved protection switches."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parent.parent
GUARD, FINGERPRINT = ROOT / "bin/ai-vault-live-guard.py", ROOT / "bin/ai-vault-git-fingerprint.py"
sys.dont_write_bytecode = True
SWITCH = Path(tempfile.mkdtemp()) / "settings.json"
os.environ["AI_VAULT_SETTINGS"] = str(SWITCH)


def switch(on):
    SWITCH.with_suffix(".new").write_text(json.dumps({"live_mount_guard": on}))
    SWITCH.with_suffix(".new").replace(SWITCH)


switch(True)


def git(repo, *words):
    subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@t", *words], cwd=repo, check=True, capture_output=True)


def session(change, setup=lambda repo: git(repo, "init", "-q"), before=None, stop=None, pid=0):
    """Run the guard around change(). Returns exit code (None: still watching), report, seconds, stopped."""
    with tempfile.TemporaryDirectory() as folder:
        folder = Path(folder)
        repo = folder / "a project"
        repo.mkdir()
        setup(repo)
        if before is None:
            before = subprocess.run([sys.executable, "-I", FINGERPRINT, repo], check=True, capture_output=True).stdout
        guard = subprocess.Popen(
            [sys.executable, "-I", GUARD, repo, "--interval", "0.05", "--ready-file", folder / "ready",
             "--stop-with-pid", str(pid), "--", *(stop or ["touch", folder / "stopped"])],
            stdin=subprocess.PIPE, stderr=subprocess.PIPE)
        guard.stdin.write(before)
        guard.stdin.close()
        while guard.poll() is None and not (folder / "ready").exists():
            time.sleep(0.01)
        started = time.monotonic()
        if guard.poll() is None:
            change(repo)
        try:
            code = guard.wait(1 if stop is None else 20)
        except subprocess.TimeoutExpired:
            code = None
            guard.kill()
            guard.wait()
        return code, guard.stderr.read().decode(), time.monotonic() - started, (folder / "stopped").exists()


def hook(repo):
    (repo / ".git/hooks/pre-commit").write_text("#!/bin/sh\n")


def commit(repo):
    (repo / "file").write_text("x")
    git(repo, "add", ".")
    git(repo, "commit", "-qm", "work")
    git(repo, "checkout", "-qb", "topic")


for name, change in {
    "hook": hook,
    "hook with a hostile name": lambda repo: (repo / ".git/hooks/a\n\033]0;x\007").write_text("x"),
    "core.hooksPath": lambda repo: git(repo, "config", "core.hooksPath", "tools"),
    "config removed": lambda repo: (repo / ".git/config").unlink(),
    "nested repository": lambda repo: (repo / "sub").mkdir() or git(repo / "sub", "init", "-q"),
}.items():
    code, report, seconds, stopped = session(change)
    assert code == 3 and stopped and "\033" not in report, (name, code, report)
    print(f"PASS: {name} stops the session after {seconds:.2f} s")
code, report, _, stopped = session(git_init := lambda repo: git(repo, "init", "-q"), setup=lambda repo: None)
assert code == 3 and stopped
code, report, _, stopped = session(commit)
assert code is None and not stopped, (code, report)
print("PASS: a new repository stops the session; add, commit and a new branch do not")

# A change between the first check and the start of the guard is not missed.
code, _, _, stopped = session(lambda repo: None, setup=lambda repo: (git(repo, "init", "-q"), hook(repo)), before=b"")
assert code == 3 and stopped
code, report, _, stopped = session(lambda repo: None, before=b'check-failed  "before"\n')
assert code == 1 and not stopped
print("PASS: early changes are found, and a failed first check refuses the session")

code, report, _, stopped = session(lambda repo: repo.rename(repo.with_name("gone")))
assert code is None or code == 3
code, report, _, _ = session(lambda repo: repo.rename(repo.with_name("gone")), stop=["true"])
assert code == 3 and "could not be checked" in report, (code, report)
code, report, _, _ = session(hook, stop=["false"])
assert code == 4 and "COULD NOT BE STOPPED" in report
print("PASS: an unreadable project stops the session, and a failing stop is reported")


def turned_on_later(repo):
    hook(repo)  # while the guard is off: only the warning after the session
    time.sleep(0.3)
    switch(True)
    time.sleep(0.3)
    git(repo, "config", "core.hooksPath", "tools")


def turned_off(repo):
    switch(False)
    time.sleep(0.3)
    hook(repo)


switch(False)
code, report, seconds, stopped = session(turned_on_later)
assert code == 3 and stopped and "config" in report and "pre-commit" not in report, (code, report)
code, report, _, stopped = session(turned_off)
assert code is None and not stopped, report
SWITCH.write_text("{")
assert session(hook)[0] == 3
switch(True)
print("PASS: the guard follows its switch during a session, and a damaged switch counts as on")
ended = subprocess.Popen(["true"])
ended.wait()
assert session(lambda repo: None, pid=ended.pid)[0] == 0
print("PASS: the guard ends with its terminal")

with tempfile.TemporaryDirectory() as folder:
    path = Path(folder) / "sub/settings.json"
    sys.path.insert(0, str(ROOT / "bin"))
    import ai_vault_actions as actions  # noqa: E402
    actions.switches.PATH = str(path)

    buttons = actions.Actions("/none", "/none", "/none", lambda: [])
    asked = []
    buttons._ask = lambda *words: asked.append(words)
    assert actions.read_protection() == {"network_isolation": False, "live_mount_guard": False}
    buttons._protect("network_isolation:on")
    assert actions.read_protection() == {"network_isolation": True, "live_mount_guard": False} and not asked
    assert path.stat().st_mode & 0o777 == 0o600

    def cancel(*words):
        raise actions.Cancelled
    buttons._ask = cancel
    try:
        buttons._protect("network_isolation:off")
        raise AssertionError("turned off without the macOS window")
    except actions.Cancelled:
        assert actions.read_protection()["network_isolation"]
    for bad in ("network_isolation:maybe", "other:on", ""):
        try:
            buttons._protect(bad)
            raise AssertionError(bad)
        except actions.Refused:
            pass
    for damaged in ("{", "[]"):
        path.write_text(damaged)
        assert actions.read_protection() is None
        try:
            buttons._protect("live_mount_guard:on")
            raise AssertionError("a file that cannot be read was replaced")
        except actions.Refused as error:
            assert str(path) in str(error) and path.read_text() == damaged

    # The activity log keeps its settings in the same file.
    path.write_text('{"network_isolation": "no", "activity_log": false, "activity_keep_days": 7, "later": [1]}')
    assert actions.read_protection() is None
    buttons._protect("live_mount_guard:on")
    saved = json.loads(path.read_text())
    assert saved.pop("live_mount_guard_changed") and actions.network_changed() == 0
    assert saved == {"network_isolation": True, "live_mount_guard": True, "activity_log": False,
                     "activity_keep_days": 7, "later": [1]}, saved
    actions.activity.SETTINGS = str(path)
    actions.activity.save_settings(activity_keep_days=30)
    assert actions.read_protection() == {"network_isolation": True, "live_mount_guard": True}
    path.write_text('{"live_mount_guard": true, "activity_keep_days": "damaged"}')
    buttons._protect("network_isolation:on")
    assert json.loads(path.read_text())["activity_keep_days"] == "damaged"
    link = path.with_name("link.json")
    link.symlink_to(path)
    actions.switches.PATH = str(link)
    buttons._protect("network_isolation:on")
    assert link.is_symlink() and link.resolve() == path.resolve()
print("PASS: switches are saved, turning one off needs the macOS window, damage is not 'off', other settings stay")
