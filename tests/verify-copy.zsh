#!/bin/zsh
export AI_VAULT_LIVE_SWITCH=off AI_VAULT_SETTINGS=/nonexistent/settings.json  # not the settings of this Mac
set -eu
source "${0:A:h:h}/shell/ai-sandbox.zsh"
AI_VAULT_RSYNC=$("$AI_VAULT_HOME/bin/ai-sandbox" rsync-path)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
AI_VAULT_LIMA="$tmp/lima"
guest="$tmp/guest"
mkdir -p "$AI_VAULT_LIMA/test-vm" "$guest" "$tmp/source"
mkfifo "$tmp/source/run.pipe"
print original > "$tmp/source/edited"
print original > "$tmp/source/deleted"
limactl() {
  [[ "$7" == /workspace && "$8" == sudo ]] || return 1
  command bash -c 'sudo() { "$@"; }
  '"$5" _ "$guest/workspace" "$8"
}
_ai_vault_rsync() {
  local -a args=("$@")
  [[ "${args[-1]}" != lima-*:/* ]] || args[-1]="$guest/workspace/"
  [[ "${copy_fail:-0}" == 0 || "${args[-1]}" != "$guest/workspace/" ]] || return 1
  sleep "${copy_delay:-0}"
  command "$AI_VAULT_RSYNC" "${args[@]}"
}
print '!' > "$tmp/source/.vaultignore"
if _ai_vault_copy_workspace test-vm "$tmp/source"; then exit 1; fi
[[ ! -e "$guest/workspace" ]]
command unlink "$tmp/source/.vaultignore"
_ai_vault_copy_workspace test-vm "$tmp/source"
print agent > "$guest/workspace/edited"
print created > "$guest/workspace/created"
rm "$guest/workspace/deleted"
print host-new > "$tmp/source/edited"
_ai_vault_copy_workspace test-vm "$tmp/source"
[[ "$(cat "$guest/workspace/edited")" == agent ]]
[[ -f "$guest/workspace/created" && ! -e "$guest/workspace/deleted" ]]
if _ai_vault_copy_workspace test-vm "$tmp/other"; then exit 1; fi
mkdir "$AI_VAULT_LIMA/test-vm/.copy-lock"
if _ai_vault_copy_workspace test-vm "$tmp/source"; then exit 1; fi
rmdir "$AI_VAULT_LIMA/test-vm/.copy-lock"
rm "$AI_VAULT_LIMA/test-vm/.copy-source"
if _ai_vault_copy_workspace test-vm "$tmp/source"; then exit 1; fi
[[ "$(cat "$guest/workspace/edited")" == agent ]]
rm -rf "$guest/workspace"
copy_fail=1
if _ai_vault_copy_workspace test-vm "$tmp/source"; then exit 1; fi
[[ ! -e "$AI_VAULT_LIMA/test-vm/.copy-source" ]]
leftovers=("$AI_VAULT_LIMA/test-vm"/.copy-baseline-*(N))
(( ${#leftovers} == 0 ))
copy_fail=0
if _ai_vault_copy_workspace test-vm "$tmp/source"; then exit 1; fi
rm -rf "$guest/workspace"
copy_delay=1 _ai_vault_copy_workspace test-vm "$tmp/source" &
worker=$!
for n in {1..100}; do
  [[ -d "$AI_VAULT_LIMA/test-vm/.copy-lock" ]] && break
  sleep 0.01
done
if _ai_vault_copy_workspace test-vm "$tmp/source"; then exit 1; fi
wait "$worker"
[[ -f "$AI_VAULT_LIMA/test-vm/.copy-source" ]]
print 'PASS: reconnect preserves edits/creation/deletion; wrong source, legacy, interrupted and concurrent initialization fail safely'

if [[ "${1:-}" == --refresh ]]; then
  print archive-me > "$guest/workspace/agent-file"
  old_generation=$(cat "$AI_VAULT_LIMA/test-vm/.copy-generation")
  _ai_vault_copy_workspace test-vm "$tmp/source" 1
  [[ "$(cat "$AI_VAULT_LIMA/test-vm/.copy-generation")" != "$old_generation" ]]
  [[ -f "$guest/workspace/edited" && ! -e "$guest/workspace/agent-file" ]]
  archived=("$guest"/workspace-backup.*/workspace/agent-file)
  [[ "$(cat "$archived[1]")" == archive-me ]]
  print 'PASS: confirmed refresh archives unpulled files before replacement'
else
  if _ai_vault_copy_workspace test-vm "$tmp/source" 1 </dev/null; then exit 1; fi
fi
