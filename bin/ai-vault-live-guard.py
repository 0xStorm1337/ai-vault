#!/usr/bin/env python3
"""Stop a live-mount session as soon as the guest changes a file that can make host Git run a program.

The launcher passes the fingerprint from before the session on stdin, and the stop command after `--`.
This narrows the time in which a planted hook could run on the Mac to about one interval plus one scan.
It cannot make that time zero. When the check itself keeps failing, the session is stopped too.

It follows its switch during the session: it rests while the live-mount guard is off, and when it is turned on
it watches for changes from that moment.

Exit codes: 0 session over, 1 could not start, 3 session stopped, 4 a change was found but stopping failed.
"""
import argparse
import importlib.util
import json
import os
import subprocess
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import ai_vault_switches as switches  # noqa: E402

MAX_FAILED_SCANS = 3
STOP_ATTEMPTS = 5
MAX_NAMES = 20


def load_fingerprint():
    path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "ai-vault-git-fingerprint.py")
    spec = importlib.util.spec_from_file_location("ai_vault_git_fingerprint", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module.Fingerprint


Fingerprint = load_fingerprint()


def scan(root):
    """The same names and digests that ai-vault-git-fingerprint.py prints."""
    if not os.path.isdir(root):
        raise OSError("the folder is gone")
    return {json.dumps(os.fsencode(name).decode("utf-8", "replace")): digest
            for name, digest in Fingerprint(root).scan().items()}


def parse(text):
    """Read the printed fingerprint. Names are JSON, so one line is always one file."""
    entries = {}
    for line in text.splitlines():
        if not line:
            continue
        digest, separator, name = line.partition("  ")
        if not separator or digest == "check-failed":
            raise ValueError("the check before the session did not finish")
        json.loads(name)
        entries[name] = digest
    return entries


def changes(before, after):
    return sorted(name for name in before.keys() | after.keys() if before.get(name) != after.get(name))


def alive(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        pass
    return True


def report(text):
    print(text, file=sys.stderr, flush=True)


def stop(command):
    for attempt in range(STOP_ATTEMPTS):
        try:
            if subprocess.run(command, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                              stderr=subprocess.DEVNULL, timeout=60).returncode == 0:
                return 3
        except (OSError, subprocess.TimeoutExpired):
            pass
        time.sleep(min(attempt + 1, 3) / 2)
    report("THE SESSION COULD NOT BE STOPPED. Stop it yourself now: " + " ".join(command))
    return 4


def watch(root, before, interval, pid, command, ready):
    failed, first = 0, True
    while True:
        started = time.monotonic()
        found = []
        try:
            if not switches.is_on("live_mount_guard"):
                before, failed = None, 0
            else:
                now = scan(root)
                found, failed = [] if before is None else changes(before, now), 0
                before = now if before is None else before
        except Exception as error:  # an unreadable project must never look like an unchanged one
            failed += 1
            if failed >= MAX_FAILED_SCANS:
                report(f"The project could not be checked ({type(error).__name__}), so the session was stopped.")
                return stop(command)
        if found:
            report("Files that can run programs on your Mac were changed, so the session was stopped:")
            for name in found[:MAX_NAMES]:
                report("  " + name)
            if len(found) > MAX_NAMES:
                report(f"  ... and {len(found) - MAX_NAMES} more")
            return stop(command)
        if first and not failed:
            first = False
            if ready:
                with open(ready, "w") as handle:
                    handle.write("ready\n")
        # A very large project takes long to scan: rest at least as long as the scan took.
        time.sleep(max(interval, time.monotonic() - started))
        if pid and not alive(pid):
            return 0


def main():
    parser = argparse.ArgumentParser(description="Stop a session when files that host Git can run are changed.")
    parser.add_argument("root")
    parser.add_argument("--interval", type=float, default=1.0)
    parser.add_argument("--stop-with-pid", type=int, default=0)
    parser.add_argument("--ready-file", default="")
    parser.add_argument("command", nargs="+", help="the stop command, after --")
    args = parser.parse_args()
    try:
        before = parse(sys.stdin.read())
    except ValueError as error:
        if not switches.is_on("live_mount_guard"):
            before = None
        else:
            report(f"The live-mount guard did not start: {error}.")
            return 1
    return watch(os.path.realpath(args.root), before, max(0.05, args.interval), args.stop_with_pid,
                 args.command, args.ready_file)


if __name__ == "__main__":
    sys.exit(main())
