"""The protection switches, read by the dashboard, the web gate and the live-mount guard."""
import json
import os
import tempfile
import time

PATH = os.environ.get("AI_VAULT_SETTINGS") or os.path.expanduser("~/.config/ai-vault/settings.json")
NAMES = ("network_isolation", "live_mount_guard")


def _read():
    """The whole settings file, which also holds the settings of the activity log."""
    try:
        with open(PATH, encoding="utf-8") as handle:
            data = json.load(handle)
    except FileNotFoundError:
        return {}
    if not isinstance(data, dict):
        raise ValueError("damaged settings")
    return data


def load():
    """The whole settings file. Raises ValueError when the file or a switch is damaged."""
    data = _read()
    if not all(isinstance(data.get(name, False), bool) for name in NAMES):
        raise ValueError("damaged settings")
    return data


def save(name, on):
    """Set one switch. All other settings in the file stay, also damaged ones of other features.

    A damaged switch counted as on, so it is saved as on. Raises ValueError when nothing in the file can be read:
    writing a new one would silently reset the settings of the activity log.
    """
    data = _read()
    data.update({other: True for other in NAMES if not isinstance(data.get(other, False), bool)})
    data.update({name: on, name + "_changed": time.time()})
    path = os.path.realpath(PATH)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    handle, new = tempfile.mkstemp(dir=os.path.dirname(path))  # private to this user
    try:
        with os.fdopen(handle, "w", encoding="utf-8") as stream:
            json.dump(data, stream, indent=2)
        os.replace(new, path)
    except BaseException:
        os.unlink(new)
        raise


def is_on(name):
    """During a session, a file that cannot be read counts as on."""
    try:
        return load().get(name, False)
    except (OSError, ValueError):
        return True
