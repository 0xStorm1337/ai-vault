#!/usr/bin/env bash
# install.sh: Idempotent installer for ai-vault on Apple Silicon macOS (26+).
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SKIP_BUILD=0
SKIP_BREW=0
BUNDLED=0  # started by ai-vault.app, which brings its own icon and keeps an existing image

for arg in "$@"; do
  case "$arg" in
    --skip-build) SKIP_BUILD=1 ;;
    --skip-brew)  SKIP_BREW=1 ;;
    --bundled)    BUNDLED=1 ;;
    -h|--help)
      echo "Usage: ./install.sh [--skip-brew] [--skip-build]"
      exit 0
      ;;
  esac
done

echo "==> Checking platform prerequisites..."
if [[ "$(uname -s)" != "Darwin" || "$(uname -m)" != "arm64" ]]; then
  echo "Error: ai-vault requires macOS on Apple Silicon (arm64)." >&2
  exit 1
fi
if ! command -v brew >/dev/null 2>&1; then
  echo "Error: Homebrew is required. Install from https://brew.sh" >&2
  exit 1
fi
# The image builder and the base VM run x86_64 programs with Rosetta. Without it both fail with a VM error.
has_rosetta() { arch -x86_64 /usr/bin/true 2>/dev/null; }
if ! has_rosetta; then
  echo "==> Installing Apple's Rosetta (Apple asks you to accept its license)..."
  if [[ -t 0 ]]; then softwareupdate --install-rosetta || true; fi
  if ! has_rosetta; then
    echo "Error: Rosetta is required. Run this in Terminal, then ./install.sh again: softwareupdate --install-rosetta" >&2
    exit 1
  fi
fi

chmod +x "$REPO_ROOT/bin/ai-proxy" "$REPO_ROOT/bin/ai-sandbox"
[[ ! -f "$REPO_ROOT/tests/verify.sh" ]] || chmod +x "$REPO_ROOT/tests/verify.sh"  # not in ai-vault.app

if (( ! SKIP_BREW )); then
  echo "==> Ensuring lima, container, and jq are installed..."
  for pkg in lima container jq rsync; do
    if ! brew list --formula "$pkg" >/dev/null 2>&1; then
      brew install "$pkg"
    fi
  done

  echo "==> Ensuring Apple container service & kernel are ready..."
  if ! container system status >/dev/null 2>&1; then
    brew services start container
    sleep 2
  fi
  # There is no command to list kernels, and setting the same one again is an error.
  if [[ ! -e "$HOME/Library/Application Support/com.apple.container/kernels/default.kernel-arm64" ]]; then
    container system kernel set --recommended
  fi
fi

"$REPO_ROOT/bin/ai-sandbox" check-rsync || exit 1

if (( BUNDLED )) && container image inspect ai-ephemeral >/dev/null 2>&1; then
  echo "==> Keeping the ai-ephemeral image. Update it with vault-upgrade."
  SKIP_BUILD=1
fi
if (( ! SKIP_BUILD )); then
  echo "==> Building ai-ephemeral microVM image (Node 22 + OpenCode v2)..."
  # The container network has no IPv6 route, and its DNS relay fails on long IPv6 answers (registry.npmjs.org).
  container build --dns-option no-aaaa -t ai-ephemeral "$REPO_ROOT/docker"
  container builder stop >/dev/null 2>&1 || true
fi

if [[ -d "/Applications/iTerm.app" ]]; then
  echo "==> Installing iTerm2 Dynamic Profiles (AI Vault & AI Ephemeral)..."
  ITERM_DIR="$HOME/Library/Application Support/iTerm2/DynamicProfiles"
  mkdir -p "$ITERM_DIR"
  cp "$REPO_ROOT/iterm2/ai-sandbox.json" "$ITERM_DIR/ai-sandbox.json"
fi

if (( BUNDLED )); then
  # An icon from an older installation would still open the older code.
  old="$HOME/Applications/ai-vault.app"
  if [[ ! -L "$old" && "$(plutil -extract CFBundleIdentifier raw "$old/Contents/Info.plist" 2>/dev/null)" == ai-vault.dashboard ]]; then
    echo "==> Removing the older ai-vault icon from ~/Applications..."
    rm -rf "$old"
  fi
else
  echo "==> Installing the ai-vault app (buttons for each command, and the activity log)..."
  "$REPO_ROOT/bin/ai-sandbox" app || true
fi

echo "==> Wiring shell integration into ~/.zshrc..."
ZSHRC="$HOME/.zshrc"
touch "$ZSHRC"
START_MARK="# >>> ai-vault >>>"
END_MARK="# <<< ai-vault <<<"
python3 -I - "$ZSHRC" "$START_MARK" "$END_MARK" "${REPO_ROOT}/shell/ai-sandbox.zsh" <<'PY'
import contextlib
import os
import shlex
import stat
import sys
import tempfile

# Bytes only: ~/.zshrc may hold a literal carriage return (bindkey) or text that is not UTF-8.
path, start, end = map(os.fsencode, sys.argv[1:4])
block = start + b"\nsource " + os.fsencode(shlex.quote(sys.argv[4])) + b"\n" + end
target = os.path.realpath(path)  # Keep a symlinked ~/.zshrc a symlink.
with open(target, "rb") as f:
    old = f.read()
    info = os.fstat(f.fileno())

s = old.find(start)
if s != -1:
    e = old.find(end, s + len(start))
    if e == -1:
        print(
            f"Error: {sys.argv[1]} contains '{sys.argv[2]}' without a matching '{sys.argv[3]}'. "
            "Fix or remove the incomplete block and re-run ./install.sh.",
            file=sys.stderr,
        )
        sys.exit(1)
    new = old[:s] + block + old[e + len(end):]
else:
    sep = b"" if not old or old.endswith(b"\n") else b"\n"
    new = old + sep + b"\n" + block + b"\n"
if new == old:
    sys.exit(0)

# Replace the file in one step, so that an interrupted install never leaves half of it.
fd, tmp = tempfile.mkstemp(prefix=b".zshrc.ai-vault.", dir=os.path.dirname(target))
try:
    with open(fd, "wb") as f:
        f.write(new)
        with contextlib.suppress(PermissionError):
            os.fchown(fd, info.st_uid, info.st_gid)
        os.fchmod(fd, stat.S_IMODE(info.st_mode))
        f.flush()
        os.fsync(fd)
    os.replace(tmp, target)
except BaseException:
    with contextlib.suppress(FileNotFoundError):
        os.unlink(tmp)
    raise
PY

echo ""
echo "ai-vault installed successfully!"
echo ""
if (( BUNDLED )); then
  echo "The ai-vault window opens now. The commands work in new Terminal windows."
  exit 0
fi
echo "Next: open the ai-vault app and follow the buttons (Create your vault, Unlock it, ...):"
echo "    open ~/Applications/ai-vault.app"
echo ""
echo "Or use the commands from the README in a new Terminal window. vault-ui --demo shows sample data."
