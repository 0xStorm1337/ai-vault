#!/bin/bash
# The program inside ai-vault.app. The app carries the code; it runs from a private copy in the user's
# Library, so that an open session never loses its files when the app is replaced or moved.
set -u
resources="$(cd "$(dirname "${BASH_SOURCE[0]}")/../Resources" && pwd)"
source_dir="$resources/ai-vault"
support="$HOME/Library/Application Support/ai-vault"
code="$support/code"

mkdir -p "$HOME/Library/Logs"
exec 2>> "$HOME/Library/Logs/ai-vault.log"
log() { echo "$(date '+%F %T') $*" >&2; }
log "start $(cat "$source_dir/VERSION") from $resources"

# "activate" brings the window to the front: without it, it can open behind the others.
say() { log "message: $1"; /usr/bin/osascript -e 'on run argv' -e 'tell current application to activate' -e 'display alert "ai-vault" message (item 1 of argv)' -e 'end run' "$1" >/dev/null; }
ask() {  # $1 text, $2 button. Fails on Cancel.
  log "question: $2"
  /usr/bin/osascript -e 'on run argv' -e 'tell current application to activate' -e 'display dialog (item 1 of argv) with title "ai-vault" buttons {"Cancel", item 2 of argv} default button 2 cancel button 1' \
    -e 'end run' "$1" "$2" >/dev/null
}

case "$resources" in
  /Volumes/*) say "Drag ai-vault into your Applications folder first, then open it there."; exit 0 ;;
esac

# Install or update the private copy. The old one stays in place until the new one is complete.
if ! cmp -s "$source_dir/VERSION" "$code/VERSION"; then
  new="$support/code.new" old="$support/code.old"
  mkdir -p "$support" && rm -rf "$new" "$old" && mkdir "$new" &&
    (cd "$source_dir" && tar cf - --exclude ./VERSION .) | (cd "$new" && tar xf -) && cat "$source_dir/VERSION" > "$new/VERSION" ||
    { say "The files could not be copied to $support."; exit 1; }
  [[ ! -e "$code" ]] || mv "$code" "$old"
  log "installing the new version"
  mv "$new" "$code" && rm -rf "$old" || { say "The files could not be copied to $support."; exit 1; }
fi

brew_bin="${AI_VAULT_BREW_BIN:-/opt/homebrew/bin}"
ready=1
for tool in limactl container jq rsync; do [[ -x "$brew_bin/$tool" ]] || ready=0; done
if ! grep -Fqs "source '$code/shell/ai-sandbox.zsh'" "$HOME/.zshrc" &&
   ! grep -Fqs "source \"$code/shell/ai-sandbox.zsh\"" "$HOME/.zshrc"; then
  ready=0
fi

log "ready: $ready"
if (( ! ready )); then
  if [[ ! -x "$brew_bin/brew" ]]; then
    if ask "ai-vault needs Homebrew, which installs its tools. Install Homebrew from brew.sh, then open ai-vault again." "Open brew.sh"; then
      /usr/bin/open https://brew.sh
    fi
    exit 0
  fi
  ask "ai-vault has to finish its setup in a Terminal window. It installs Lima, Apple container, jq and rsync with Homebrew if they are missing, and adds the ai-vault commands to your ~/.zshrc. The first time takes several minutes." "Set up" || exit 0
  script="$(mktemp -d)/ai-vault-setup.command"
  {
    printf '#!/bin/bash\nexport PATH=%q:"$PATH"\n' "$brew_bin"
    printf '/bin/bash %q --bundled && open %q\n' "$code/install.sh" "$(cd "$resources/../.." && pwd)"
    printf 'rm -rf %q\n' "$(dirname "$script")"
  } > "$script"
  chmod +x "$script"
  /usr/bin/open "$script"
  exit 0
fi

/bin/bash "$code/bin/ai-sandbox" ui >/dev/null && { log "dashboard opened"; exit 0; }
say "The dashboard could not open. Open Terminal and run vault-ui to see the error."
exit 1
