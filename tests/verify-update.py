#!/usr/bin/env python3
"""A dashboard that runs while ai-vault is updated must end: its pages would be newer than its program."""
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parent.parent
with tempfile.TemporaryDirectory() as folder:
    for name in ("bin", "ui"):
        shutil.copytree(ROOT / name, Path(folder) / name)
    for changed in ("bin/ai_vault_actions.py", "ui/app.js"):
        server = subprocess.Popen([sys.executable, "-I", f"{folder}/bin/ai-vault-ui.py", "--demo", "--no-open"],
                                  stdout=subprocess.PIPE)
        server.stdout.readline()
        time.sleep(7)
        assert server.poll() is None, "it ended without an update"
        os.utime(Path(folder) / changed)
        assert server.wait(12) == 0
print("PASS: an updated ai-vault ends its old dashboard")
