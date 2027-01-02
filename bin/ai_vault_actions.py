#!/usr/bin/env python3
"""
What the buttons of the dashboard do.

The page can only name an action from ACTIONS and, for some, a target from a fixed or known list. It cannot
pass a command, a path or a secret. Passphrases, API keys and folders are asked for in macOS windows, and
deleting needs a confirmation there. So a page that got hold of the key still cannot read a secret or delete
anything by itself. Secrets go to the tools through stdin, never as an argument or into the job output.

Zero external dependencies (Python 3 standard library only).
"""

from datetime import datetime
import getpass
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import subprocess
import tempfile
import threading
import time

import ai_vault_activity as activity
import ai_vault_switches as switches

ROOT = Path(__file__).resolve().parent.parent
OSASCRIPT = "/usr/bin/osascript"
DISKUTIL = "/usr/sbin/diskutil"
OPEN = "/usr/bin/open"
SECURITY = "/usr/bin/security"
MIN_PASSPHRASE = 12

# The launcher (_ai_vault_protection) reads the same file when a session starts.
PROTECTIONS = {"network_isolation": "network isolation", "live_mount_guard": "the live-mount guard"}
MAX_LINES = 200
KEY_CACHE_SECONDS = 15
BASES = ("vault-base", "vault-base-macos")
KEYS = {  # name: (label, Keychain service)
    "anthropic": ("Anthropic", "ANTHROPIC_API_KEY"),
    "openai": ("OpenAI", "OPENAI_API_KEY"),
    "gemini": ("Gemini", "GEMINI_API_KEY"),
    "openrouter": ("OpenRouter", "OPENROUTER_API_KEY"),
    "ollama": ("Ollama Cloud", "OLLAMA_API_KEY"),
    "github": ("GitHub", "AI_VAULT_SERVICE_GITHUB"),
}
TERMINAL = {  # name: (command, needs a folder, machine or vault it needs, last word to ask for)
    "opencode": ("oc", True, "vault-base", None),
    "opencode-copy": ("oc --copy", True, "vault-base", None),
    "shell": ("vault", True, "vault-base", None),
    "pull": ("vault-pull", True, "vault-base", None),
    "pull-apply": ("vault-pull --apply", True, "vault", "stage"),
    "tmp": ("ai-tmp", False, None, None),
    "tmp-live": ("ai-tmp .", True, None, None),
    "tmp-copy": ("ai-tmp --copy", True, None, None),
    "tmp-apply": ("ai-tmp --copy --apply", True, None, None),
    "tmp-shell": ("ai-tmp shell", False, None, None),
    "second": ("oc --name", True, "vault-base", "name"),
    "shared": ("oc --shared", True, "vault-base", None),
    "github": ("oc --github", True, "vault-base", "repo"),
    "once": ("vault-once", True, "vault-base", None),
    "refresh-copy": ("vault --refresh-copy", True, "vault-base", None),
    "rebind": ("vault --rebind", True, "vault-base", None),
    "excludes": ("vault-copy-excludes", True, None, None),
    "macos-base": ("vault-init-base --os macos", False, "vault", None),
    "macos": ("vault --os macos --no-proxy", True, "vault-base-macos", None),
    "macos-pull": ("vault-pull --os macos", True, "vault-base-macos", None),
}
QUESTIONS = {
    "name": ("Name for the second machine, for example worker-2 (small letters, digits and hyphens).",
             re.compile(r"[a-z0-9](?:[a-z0-9-]{0,21}[a-z0-9])?")),
    "repo": ("Which GitHub repository may the agent read? Type owner/name.",
             re.compile(r"[A-Za-z0-9][A-Za-z0-9-]*/(?!\.+$)[A-Za-z0-9._-]+")),
}
ANSI = re.compile(r"\x1b(?:\[[0-?]*[ -/]*[@-~]|\][^\x07\x1b]*(?:\x07|\x1b\\)?|[@-_])")

# All texts are arguments, never part of the script.
ASK_SECRET = """on run argv
  tell current application to activate
  set answer to display dialog (item 1 of argv) with title "ai-vault" default answer "" with hidden answer ¬
    buttons {"Cancel", item 2 of argv} default button 2 cancel button 1 with icon (POSIX file (item 3 of argv))
  return text returned of answer
end run"""
ASK_TEXT = """on run argv
  tell current application to activate
  set answer to display dialog (item 1 of argv) with title "ai-vault" default answer "" ¬
    buttons {"Cancel", "Continue"} default button 2 cancel button 1 with icon (POSIX file (item 2 of argv))
  return text returned of answer
end run"""
CONFIRM = """on run argv
  tell current application to activate
  display dialog (item 1 of argv) with title "ai-vault" buttons {"Cancel", item 2 of argv} ¬
    default button 1 cancel button 1 with icon caution
end run"""
ASK_FOLDER = """on run argv
  tell current application to activate
  return POSIX path of (choose folder with prompt (item 1 of argv))
end run"""


class Refused(Exception):
    """The text is shown on the page."""


class Cancelled(Exception):
    pass


def read_protection():
    """On or off for each switch, or None when the file cannot be read."""
    try:
        data = switches.load()
    except (OSError, ValueError):
        return None
    return {name: data.get(name, False) for name in PROTECTIONS}


def network_changed():
    """When network isolation was last switched here, or 0."""
    try:
        return float(switches.load().get("network_isolation_changed", 0))
    except (OSError, ValueError, TypeError):
        return 0


def started(settings):
    """When a container was created. Unknown counts as now."""
    try:
        text = settings["creationDate"]
        if isinstance(text, (int, float)):  # seconds since 2001
            return text + 978307200
        return datetime.fromisoformat(text.replace("Z", "+00:00")).timestamp()
    except (KeyError, ValueError, AttributeError):
        return time.time()


def throwaway_containers():
    """Running ai-tmp containers. None means that Apple's container tool did not answer."""
    program = shutil.which("container") or shutil.which("container", path="/opt/homebrew/bin:/usr/local/bin")
    if not program:
        return []
    quiet = {"stdin": subprocess.DEVNULL, "stderr": subprocess.DEVNULL, "timeout": 15}
    try:
        # Ask for the service first: without it no container runs, but "list" can wait for it until the timeout.
        if subprocess.run([program, "system", "status"], stdout=subprocess.DEVNULL, check=False, **quiet).returncode:
            return []
        answer = subprocess.run([program, "list", "--format", "json"], stdout=subprocess.PIPE, check=True, **quiet)
        found = []
        for box in json.loads(answer.stdout or b"[]"):
            settings = box["configuration"]
            if "ai-ephemeral" not in settings["image"]["reference"]:
                continue
            labels, mounts = settings.get("labels") or {}, settings.get("mounts") or []
            # Without a label it was started by an older version, which had no switches.
            guard = labels.get("ai-vault.guard", "0" if mounts else "none")
            found.append({"name": settings["id"], "isolated": labels.get("ai-vault.isolated") == "1",
                          "guarded": guard in ("1", "none"), "gated": labels.get("ai-vault.gate") == "1", "used": True, "since": started(settings),
                          "folder": mounts[0].get("source") if mounts else None})
        return found
    except (OSError, ValueError, KeyError, TypeError, AttributeError, subprocess.SubprocessError):
        return None


class Actions:
    def __init__(self, volume, lima, bundle, machines):
        self.volume, self.lima, self.bundle = volume, lima, bundle
        self.machines = machines  # a function that lists the VMs
        self.job = None
        self.locking = False
        self._lock = threading.RLock()
        self._window = None  # the open macOS window
        self._keys = (0.0, {})
        self._keys_gen = 0  # goes up when a job ends: an older look at the Keychain is out of date then
        self._scripts = None
        self._actions = {
            "create": self._create, "unlock": self._unlock, "lock": self._lock_vault, "setup-vm": self._setup_vm,
            "upgrade": self._upgrade, "stop": self._stop, "stop-all": self._stop_all, "stop-tmp": self._stop_tmp, "repair": self._repair,
            "delete": self._delete,
            "key-set": self._key_set, "key-remove": self._key_remove, "terminal": self._terminal,
            "protect": self._protect,
            "log": self._log, "log-keep": self._log_keep, "log-preview": self._log_preview,
            "log-clean": self._log_clean,
        }

    # ------------------------------------------------------------ for the server

    @property
    def busy(self):
        with self._lock:
            return bool(self.job and self.job["state"] in ("asking", "running"))

    def start(self, name, target=""):
        action = self._actions.get(name)
        if not action:
            raise Refused("Unknown action.")
        with self._lock:
            if self.busy:
                raise Refused("Something is still running. Wait until it has finished.")
            self.job = {"id": time.time_ns(), "action": name, "target": target, "state": "running", "lines": [],
                        "message": "", "started": activity.now_ms(), "ended": None}
        threading.Thread(target=self._run_job, args=(action, target), daemon=True).start()

    def cancel(self):
        """Closes an open question. Work that has started is not interrupted."""
        with self._lock:
            window = self._window
        if window:
            try:
                window.terminate()
            except OSError:
                pass

    def view(self):
        with self._lock:
            job = self.job
            return {**job, "lines": list(job["lines"][-MAX_LINES:])} if job else None

    def setup(self):
        return {"vault": os.path.exists(self.bundle), "keys": self._saved_keys(), "logs": self._log_settings(),
                "protection": read_protection()}

    def close(self):
        self.cancel()
        if self._scripts:
            self._scripts.cleanup()

    # ------------------------------------------------------------ jobs

    def _run_job(self, action, target):
        with self._lock:
            job = self.job
        try:
            message, state = action(target) or "Done.", "done"
        except Cancelled:
            message, state = "Cancelled. Nothing was changed.", "cancelled"
        except Refused as error:
            message, state = str(error), "failed"
        except Exception as error:  # the page must never wait forever
            message, state = f"Unexpected problem: {type(error).__name__}", "failed"
        with self._lock:
            self._keys = (0.0, {})
            self._keys_gen += 1
            self.locking = False
            job["ended"] = activity.now_ms()
            job["message"] = message
            job["state"] = state

    def _ask(self, script, *texts):
        try:
            window = subprocess.Popen([OSASCRIPT, "-e", script, *texts], stdin=subprocess.DEVNULL,
                                      stdout=subprocess.PIPE, stderr=subprocess.PIPE, cwd="/")
            with self._lock:  # together: a question that shows as open can always be cancelled
                self._window = window
                self.job["state"] = "asking"
            answer, error = window.communicate()
            code = window.returncode
        finally:
            with self._lock:
                self._window = None
                self.job["state"] = "running"
        if code < 0 or b"-128" in error:
            raise Cancelled
        if code:
            raise Refused("macOS could not show the window for your answer.")
        text = answer.decode("utf-8", "replace")
        return text[:-1] if text.endswith("\n") else text

    def _ask_secret(self, text, button):
        return self._ask(ASK_SECRET, text, button, str(ROOT / "ui/icon.icns"))

    def _run(self, command, secret=None, show=True):
        """Runs a command and returns (exit status, output). The output is shown on the page as it appears."""
        environment = {
            **os.environ, "PATH": "/opt/homebrew/bin:/opt/homebrew/sbin:" + os.environ.get("PATH", "/usr/bin:/bin"),
            "USER": os.environ.get("USER") or getpass.getuser(), "TERM": "dumb",
            "AI_VAULT_VOL": self.volume, "AI_VAULT_LIMA": self.lima, "AI_VAULT_BUNDLE": self.bundle}
        process = subprocess.Popen(command, stdin=subprocess.DEVNULL if secret is None else subprocess.PIPE,
                                   stdout=subprocess.PIPE, stderr=subprocess.STDOUT, env=environment, cwd="/")
        if secret is not None:
            try:
                process.stdin.write(secret.encode())
                process.stdin.close()
            except BrokenPipeError:
                pass
        output = []
        for raw in process.stdout:
            for part in ANSI.sub("", raw.decode("utf-8", "replace")).split("\r"):
                line = activity.clean(part.strip("\n"), [secret.strip()] if secret and secret.strip() else [])
                if line.strip():
                    output.append(line)
                    del output[:-MAX_LINES]
                    if show:
                        with self._lock:
                            self.job["lines"] = output[-MAX_LINES:]
        return process.wait(), "\n".join(output)

    def _shell(self, *words, failed):
        """One of the commands from shell/ai-sandbox.zsh."""
        code, _ = self._run(["/bin/zsh", "-c", 'source "$1" && shift && "$@"', "ai-vault",
                             str(ROOT / "shell/ai-sandbox.zsh"), *words])
        if code:
            raise Refused(failed)

    # ------------------------------------------------------------ the vault

    def _unlocked(self):
        return os.path.isdir(self.volume)

    def _need_unlocked(self):
        if not self._unlocked():
            raise Refused("Unlock the vault first.")

    def _create(self, _):
        if os.path.lexists(self.bundle):
            raise Refused("You already have a vault. It was not changed.")
        if self._unlocked():
            raise Refused(f"{self.volume} is already in use.")
        intro = (f"Choose a passphrase for your encrypted vault, with at least {MIN_PASSPHRASE} characters.\n\n"
                 "Save it in your password manager. Without it, nobody can open the vault again.")
        hint = ""
        while True:
            secret = self._ask_secret(hint + intro, "Continue")
            if len(secret) < MIN_PASSPHRASE or not secret.isprintable():
                hint = f"Please use at least {MIN_PASSPHRASE} characters, without line breaks.\n\n"
            elif self._ask_secret("Type the same passphrase again.", "Create vault") != secret:
                hint = "The two passphrases were different. Please try again.\n\n"
            else:
                break
        code, _ = self._run([DISKUTIL, "image", "create", "blank", "--encrypt", "--format", "UDSB", "--size",
                             os.environ.get("AI_VAULT_SIZE") or "150g", "--volumeName", os.path.basename(self.volume),
                             "--fs", "APFS", "--stdinpassphrase", self.bundle], secret)
        if code:
            raise Refused("macOS could not create the vault.")
        if not self._attach(secret):
            raise Refused("The vault was created, but macOS could not unlock it.")
        return "Your vault is created and unlocked."

    def _attach(self, secret):
        code, output = self._run([DISKUTIL, "image", "attach", "--stdinpassphrase", self.bundle], secret, show=False)
        if code:
            if "passphrase" in output.lower():
                return False
            with self._lock:
                self.job["lines"] = output.splitlines()
            raise Refused("macOS could not open the vault.")
        if not self._unlocked():
            raise Refused(f"The vault opened, but not at {self.volume}. Eject it in Finder and try again.")
        return True

    def _unlock(self, _):
        if self._unlocked():
            return "The vault is already unlocked."
        if not os.path.exists(self.bundle):
            raise Refused("Create your vault first.")
        text = "Type the passphrase of your vault."
        while not self._attach(self._ask_secret(text, "Unlock")):
            text = "That passphrase is not correct. Please try again."
        return "The vault is unlocked."

    def _running(self):
        return [vm["name"] for vm in self.machines() or [] if vm.get("status") == "Running"]

    def _broken(self):
        return [vm["name"] for vm in self.machines() or [] if vm.get("status") == "Broken"]

    def _lock_vault(self, _):
        if not self._unlocked():
            return "The vault is already locked."
        broken = self._broken()
        if broken:
            raise Refused(f"Repair {', '.join(broken)} first. The vault cannot be locked while a machine is broken.")
        running = self._running()
        if running:
            self._ask(CONFIRM, f"Lock the vault? This stops {', '.join(running)} and the agents in there.",
                      "Stop and lock")
        self.locking = True  # an open log file would keep the volume busy
        self._shell("vault-lock", failed="The vault is still unlocked. Close programs that use it and try again.")
        return "The vault is locked."

    # ------------------------------------------------------------ virtual machines

    def _names(self):
        self._need_unlocked()
        machines = self.machines()
        if machines is None:
            raise Refused("Lima did not answer. Is it installed?")
        return [vm["name"] for vm in machines]

    def _known(self, name):
        if name not in self._names():
            raise Refused("This virtual machine does not exist any more.")
        return name

    def _setup_vm(self, _):
        if "vault-base" in self._names():
            self._ask(CONFIRM, "Set up the base machine again? This deletes vault-base and downloads it again. "
                               "Your project machines stay.", "Set up again")
            self._shell("vault-rm", "--force", "vault-base", failed="The old base machine could not be deleted.")
        try:
            self._shell("vault-init-base",
                        failed="The setup did not finish. Check your internet connection and try again.")
        except Refused:
            # A half-finished base would look ready. It is new, so nothing of the user is in there.
            with self._lock:
                output = list(self.job["lines"])
            if "vault-base" in self._names():
                self._shell("vault-rm", "--force", "vault-base", failed="The setup did not finish. Choose Set up again.")
            with self._lock:
                self.job["lines"] = output
            raise
        return "The base machine is ready. You can start an agent now."

    def _upgrade(self, _):
        self._shell("vault-upgrade", failed="The update did not finish.")
        return "The base machine and the ai-tmp image are up to date."

    def _stop(self, name):
        self._shell("vault-stop", self._known(name), failed=f"{name} could not be stopped.")
        return f"{name} is stopped."

    def _stop_tmp(self, name):
        if name not in [box["name"] for box in throwaway_containers() or []]:
            raise Refused("This throwaway machine is not running any more.")
        program = shutil.which("container") or shutil.which("container", path="/opt/homebrew/bin:/usr/local/bin")
        if self._run([program, "kill", name])[0]:
            raise Refused("The throwaway machine could not be stopped.")
        return "The throwaway machine is stopped."

    def _stop_all(self, _):
        self._need_unlocked()
        self._shell("vault-stop", "--all", failed="Not every machine could be stopped.")
        return "All machines are stopped."

    def _repair(self, name):
        self._known(name)
        if name not in self._broken():
            raise Refused(f"{name} is not broken any more. Nothing was changed.")
        self._ask(CONFIRM, f"Repair {name}? This force-stops the machine and cuts off programs that still run in it. "
                           "Its files and your project folder stay.", "Repair")
        self._shell("vault-repair", name, failed=f"{name} could not be repaired.")
        return f"{name} is stopped and can start again. Start an agent in its project folder."

    def _delete(self, name):
        if self._known(name) in BASES:
            raise Refused("The base machine is needed for new projects. It was not deleted.")
        self._ask(CONFIRM, f"Delete {name}? Everything inside this virtual machine is lost, also changes you did not "
                           "pull. This cannot be undone. Project folders on your Mac stay.", "Delete")
        self._shell("vault-rm", name, failed=f"{name} could not be deleted.")
        return f"{name} is deleted."

    # ------------------------------------------------------------ protection

    def _protect(self, target):
        name, _, value = target.partition(":")
        if name not in PROTECTIONS or value not in ("on", "off"):
            raise Refused("Unknown switch.")
        label = PROTECTIONS[name]
        if value == "off":  # the page alone must not be able to weaken the protection
            effect = {"network_isolation": "Agents that run now get web access at once, and can send out what they have read.",
                      "live_mount_guard": "Sessions that run now lose it at once."}[name]
            self._ask(CONFIRM, f"Turn off {label}? {effect}", "Turn off")
        try:
            switches.save(name, value == "on")
        except OSError as error:
            raise Refused("The switch could not be saved.") from error
        except ValueError as error:
            raise Refused(f"{switches.PATH} is damaged and was not changed, because it also holds your activity log "
                          "settings. Correct or delete this file.") from error
        return f"{label[0].upper()}{label[1:]} is {value}."

    # ------------------------------------------------------------ API keys

    def _saved_keys(self):
        with self._lock:
            when, value = self._keys
            generation = self._keys_gen
        if not when or time.monotonic() - when > KEY_CACHE_SECONDS:
            user = os.environ.get("USER") or getpass.getuser()
            value = {name: subprocess.run(  # without -w: only checks that it exists
                [SECURITY, "find-generic-password", "-a", user, "-s", f"ai-sandbox:{service}"], check=False,
                stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0
                     for name, (_, service) in KEYS.items()}
            with self._lock:
                if generation == self._keys_gen:
                    self._keys = (time.monotonic(), value)
        return dict(value)

    def _key_set(self, name):
        if name not in KEYS:
            raise Refused("Unknown service.")
        label = KEYS[name][0]
        secret = self._ask_secret(f"Paste your {label} API key.\n\nIt is saved in your macOS Keychain. "
                                  "Virtual machines never get it.", "Save key").strip()
        if not secret:
            raise Refused("The key was empty. Nothing was saved.")
        if "\n" in secret or "\r" in secret:
            raise Refused("The key was not saved. It must be 1 to 1000 plain characters without line breaks.")
        code, _ = self._run([str(ROOT / "bin/ai-sandbox"), "keys", "set", name], secret + "\n", show=False)
        if code:
            raise Refused("The key was not saved. It must be 1 to 1000 plain characters.")
        return f"Your {label} key is saved in Keychain."

    def _key_remove(self, name):
        if name not in KEYS:
            raise Refused("Unknown service.")
        label = KEYS[name][0]
        self._ask(CONFIRM, f"Remove the {label} key from your Keychain? Agents cannot use {label} until you add "
                           "a key again.", "Remove")
        code, _ = self._run([str(ROOT / "bin/ai-sandbox"), "keys", "rm", name], show=False)
        if code:
            raise Refused("The key could not be removed.")
        return f"The {label} key is removed."

    # ------------------------------------------------------------ the activity log

    @staticmethod
    def _log_settings():
        """None if the settings file is damaged."""
        try:
            settings = activity.load_settings()
        except (OSError, ValueError):
            return None
        return {"on": settings.get("activity_log", True), "keep": settings.get("activity_keep_days")}

    @staticmethod
    def _save_log(**changes):
        try:
            activity.save_settings(**changes)
        except (OSError, ValueError) as error:
            raise Refused(f"The setting could not be saved. Check {activity.SETTINGS}.") from error

    def _log(self, value):
        if value not in ("on", "off"):
            raise Refused("Unknown setting.")
        if value == "off":  # the page alone must not be able to hide what agents do
            self._ask(CONFIRM, "Stop recording? New sessions will not appear in the activity log. Existing logs stay, "
                               "and the isolation works as before.", "Stop recording")
        self._save_log(activity_log=value == "on")
        return f"The activity log is {value} for new sessions."

    def _log_keep(self, value):
        if value not in ("1", "7", "30", "forever"):
            raise Refused("Unknown setting.")
        days = None if value == "forever" else int(value)
        if days:
            logs = activity.old_logs(self.volume, days) if self._unlocked() else None
            effect = "The vault is locked, so existing logs cannot be counted." if logs is None else \
                f"This deletes {activity.describe_logs(logs)} when the next session starts."
            self._ask(CONFIRM, f"Keep logs for {activity.keep_text(days)} only? {effect}", "Change")
        self._save_log(activity_keep_days=days)
        return f"Logs are kept for {activity.keep_text(days)}." if days else "Logs are kept forever."

    def _old_logs(self, which):
        """Returns (logs, words for them)."""
        self._need_unlocked()
        settings = self._log_settings()
        if which not in ("old", "all") or not settings or which == "old" and not settings["keep"]:
            raise Refused("Choose first how long logs are kept.")
        logs = activity.old_logs(self.volume, settings["keep"] if which == "old" else None)
        kind = f"older than {activity.keep_text(settings['keep'])}" if which == "old" else "of finished sessions"
        return logs, f"{activity.describe_logs(logs)} {kind}"

    def _log_preview(self, which):
        return f"Found {self._old_logs(which)[1]}. Nothing was deleted."

    def _log_clean(self, which):
        logs, words = self._old_logs(which)
        if not logs:
            return f"Found {words}. Nothing was deleted."
        self._ask(CONFIRM, f"Delete {words}? This cannot be undone. Running sessions are kept.", "Delete")
        activity.delete_logs(self.volume, logs)
        return f"Deleted {words}."

    # ------------------------------------------------------------ agents need a terminal

    def _ask_word(self, question):
        text, allowed = QUESTIONS[question]
        hint = ""
        while True:
            word = self._ask(ASK_TEXT, hint + text, str(ROOT / "ui/icon.icns")).strip()
            if allowed.fullmatch(word):
                return word
            hint = "That does not look right.\n\n"

    def _reviewed(self, folder):
        """The newest snapshot of vault-pull in this project."""
        found = [path for path in Path(folder).glob(".vault-pull-*") if path.is_dir() and not path.is_symlink()]
        if not found:
            raise Refused("There are no pulled changes in this folder. Choose Get changes from a copy first.")
        sealed = [path for path in found if (path / "receipt.json").is_file() and not (path / "receipt.json").is_symlink()]
        newest = max(sealed or found, key=lambda path: path.stat().st_mtime)
        when = time.strftime("%d %b, %H:%M", time.localtime(newest.stat().st_mtime))
        self._ask(CONFIRM, f"Apply the changes pulled on {when} to {folder}? Look at them first in {newest.name}.",
                  "Apply")
        return str(newest)

    def _terminal(self, name):
        if name not in TERMINAL:
            raise Refused("Unknown command.")
        command, needs_folder, needs, question = TERMINAL[name]
        if needs == "vault":
            self._need_unlocked()
        elif needs and needs not in self._names():
            raise Refused("Set up the base machine for this first.")
        folder = os.path.expanduser("~")
        if needs_folder:
            folder = self._ask(ASK_FOLDER, f"Choose the project folder for: {command}")
            if len(folder) > 1:
                folder = folder.rstrip("/")
        if question:
            command += " " + shlex.quote(self._reviewed(folder) if question == "stage" else self._ask_word(question))
        if not self._scripts:
            self._scripts = tempfile.TemporaryDirectory(prefix="ai-vault-run.")  # mode 0700
        script = os.path.join(self._scripts.name, f"ai-vault-{time.time_ns()}.command")
        lines = ["#!/bin/zsh -i"]
        lines += [f"export {key}={shlex.quote(value)}" for key, value in (
            ("AI_VAULT_VOL", self.volume), ("AI_VAULT_LIMA", self.lima), ("AI_VAULT_BUNDLE", self.bundle))]
        lines += [f"source {shlex.quote(str(ROOT / 'shell/ai-sandbox.zsh'))} || exit",
                  f"cd -- {shlex.quote(folder)} || exit", command,
                  "print '\\nFinished. You can close this window.'"]
        with open(script, "x", encoding="utf-8") as handle:
            handle.write("\n".join(lines) + "\n")
        os.chmod(script, 0o700)
        if subprocess.run([OPEN, script], check=False, stdout=subprocess.DEVNULL,
                          stderr=subprocess.DEVNULL).returncode:
            raise Refused("Terminal could not be opened.")
        return f"Opened in Terminal: {command}"
