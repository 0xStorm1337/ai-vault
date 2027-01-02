#!/bin/zsh
export AI_VAULT_LIVE_SWITCH=off AI_VAULT_SETTINGS=/nonexistent/settings.json  # not the settings of this Mac
set -eu
source "${0:A:h:h}/shell/ai-sandbox.zsh"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cd "$tmp"
export AI_VAULT_LIMA="$tmp/lima"
_ai_vault_ensure_unlocked() { print unlock >> "$tmp/calls"; }
limactl() { print -r -- "$*" >> "$tmp/calls"; return 0; }
for base in vault-base vault-base-macos; do
  : > calls
  if vault --no-proxy --name "$base" || vault-pull --name "$base" || vault-rm "$base"; then
    exit 1
  fi
  [[ ! -s calls ]] || { print -u2 "FAIL: $base reached unlock or Lima"; exit 1; }
  vault-rm --force "$base"
  grep -Fxq "delete $base" calls
done
print 'PASS: both bases reserved before unlock, explicit forced removal reaches mocked Lima'
