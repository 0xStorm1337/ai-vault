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
  if ! container system kernel list 2>/dev/null | grep -qi "default"; then
    container system kernel set --recommended
  fi
fi

"$REPO_ROOT/bin/ai-sandbox" check-rsync || exit 1

if (( ! SKIP_BUILD )); then
  echo "==> Building ai-ephemeral microVM image (Node 22 + OpenCode v2)..."
  container build -t ai-ephemeral "$REPO_ROOT/docker"
  container builder stop >/dev/null 2>&1 || true
fi

if [[ -d "/Applications/iTerm.app" ]]; then
  echo "==> Installing iTerm2 Dynamic Profiles (AI Vault & AI Ephemeral)..."
  ITERM_DIR="$HOME/Library/Application Support/iTerm2/DynamicProfiles"
  mkdir -p "$ITERM_DIR"
  cp "$REPO_ROOT/iterm2/ai-sandbox.json" "$ITERM_DIR/ai-sandbox.json"
fi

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
echo "Next steps:"
echo "  1. Reload your shell:   source ~/.zshrc"
if [[ ! -e "$HOME/.ai-vault.sparsebundle" ]]; then
  echo "  2. Create your encrypted AES-256 Vault volume (do NOT save passphrase in Keychain):"
  echo "       diskutil image create blank --encrypt --format UDSB --size 150g \\"
  echo "         --volumeName AIVault --fs APFS ~/.ai-vault.sparsebundle"
  echo "       diskutil image attach ~/.ai-vault.sparsebundle"
  echo "  3. Initialize the golden base VM (with Rosetta & OpenCode v2):"
  echo "       vault-init-base"
fi
echo "  4. Store cloud API keys in macOS Keychain for the host-side credential proxy:"
echo "       ai-keys set anthropic   # or openai | gemini | openrouter"
echo "  5. Enter a project and launch:"
echo "       cd ~/repos/my-project && oc"
