#!/usr/bin/env bash
# install.sh: Idempotent installer for ai-vault on Apple Silicon macOS (26+).
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SKIP_BUILD=0
SKIP_BREW=0

for arg in "$@"; do
  case "$arg" in
    --skip-build) SKIP_BUILD=1 ;;
    --skip-brew)  SKIP_BREW=1 ;;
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

chmod +x "$REPO_ROOT/bin/ai-proxy" "$REPO_ROOT/bin/ai-sandbox" "$REPO_ROOT/tests/verify.sh"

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

echo "==> Installing the ai-vault app (buttons for each command, and the activity log)..."
"$REPO_ROOT/bin/ai-sandbox" app || true

echo "==> Wiring shell integration into ~/.zshrc..."
ZSHRC="$HOME/.zshrc"
touch "$ZSHRC"
START_MARK="# >>> ai-vault >>>"
END_MARK="# <<< ai-vault <<<"
SOURCE_BLOCK="${START_MARK}
source \"${REPO_ROOT}/shell/ai-sandbox.zsh\"
${END_MARK}"

if grep -Fq "$START_MARK" "$ZSHRC"; then
  python3 -I - "$ZSHRC" "$START_MARK" "$END_MARK" "$SOURCE_BLOCK" <<'PY'
import sys
path, start, end, block = sys.argv[1:5]
txt = open(path, "r", encoding="utf-8").read()
s = txt.index(start)
e = txt.index(end, s) + len(end)
new_txt = txt[:s] + block + txt[e:]
open(path, "w", encoding="utf-8").write(new_txt)
PY
else
  printf '\n%s\n' "$SOURCE_BLOCK" >> "$ZSHRC"
fi

echo ""
echo "ai-vault installed successfully!"
echo ""
echo "Next: open the ai-vault app and follow the buttons (Create your vault, Unlock it, ...):"
echo "    open ~/Applications/ai-vault.app"
echo ""
echo "Or use the commands from the README in a new Terminal window. vault-ui --demo shows sample data."
