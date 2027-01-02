#!/bin/zsh
# vault-ssh against a real Lima VM, with sealed and normal networks. Needs an unlocked vault.
# It uses its own project, VM and settings file, and removes them at the end.
root="${0:A:h:h}"
source "$root/shell/ai-sandbox.zsh"
integer bad=0
pass() { print "PASS: $1"; }
fail() { print "FAIL: $1"; bad+=1; }
if [[ ! -d "$AI_VAULT_VOL" ]]; then print "The vault is locked. Unlock it, then run this again."; exit 2; fi
unset AI_VAULT_LIVE_SWITCH
project="$(mktemp -d "$HOME/tmp-ai-ssh.XXXXXX")" || exit 1
project="${project:A}"
export AI_VAULT_SETTINGS="$(mktemp -d)/settings.json" AI_VAULT_ACTIVITY=off AI_VAULT_MODE=project
vm="$("$root/bin/ai-sandbox" vm-name "$project")"
[[ "$vm" == p-* ]] || { print "No VM name."; exit 1; }  # never delete another VM
host="$HOME/.ssh/ai-vault/$vm.config"
cleanup() {
  rm -f "$host"
  LIMA_HOME="$AI_VAULT_LIMA" limactl stop --force "$vm" >/dev/null 2>&1
  LIMA_HOME="$AI_VAULT_LIMA" limactl delete --force "$vm" >/dev/null 2>&1
  rm -rf "$project" "${AI_VAULT_SETTINGS:h}"
}
trap cleanup EXIT
trap 'exit 130' INT TERM
cd "$project" && git init -q && print hello > file
switch() { print -r -- "{\"network_isolation\": $1, \"live_mount_guard\": false}" > "$AI_VAULT_SETTINGS"; }
# Like a desktop app: a connection of its own, after the vault session has ended.
app() { ssh -F "$1" -o ControlMaster=no -o ControlPath=none -o ConnectTimeout=15 "lima-$vm" "$2"; }
web='curl -s -m 10 -o /dev/null https://example.com && echo OPEN || echo closed'
lima="$AI_VAULT_LIMA/$vm/ssh.config"

for isolation in false true; do
  switch $isolation
  vault --copy --no-proxy true >/dev/null 2>&1 || fail "start with isolation $isolation"
  now="$(app "$lima" "$web" 2>/dev/null)"
  [[ "$now" == closed ]] && pass "isolation $isolation, default start: an app has no internet over SSH" || fail "isolation $isolation, default start: got '$now'"
  if out="$(vault-ssh 2>&1)"; then fail "isolation $isolation: vault-ssh accepted a sealed VM"
  elif [[ "$out" == *AI_VAULT_LIVE_SWITCH=off* && ! -e "$host" ]]; then pass "isolation $isolation: vault-ssh refuses and explains"
  else fail "isolation $isolation: refused for another reason: $out"; fi
  vault-stop "$vm" >/dev/null 2>&1
done

switch false
AI_VAULT_LIVE_SWITCH=off vault --copy --no-proxy true >/dev/null 2>&1 || fail 'start with a normal network'
if vault-ssh >/dev/null; then
  [[ "$(app "$host" "$web" 2>/dev/null)" == OPEN ]] && pass 'normal network: an app has internet over SSH' || fail 'normal network: no internet over SSH'
  workspace="$(_ai_vault_workspace "$vm" linux "$(LIMA_HOME="$AI_VAULT_LIMA" limactl list --json "$vm")")"
  [[ "$(app "$host" "cat $workspace/file" 2>/dev/null)" == hello ]] && pass 'the project copy is there' || fail 'the project copy is missing'
  vault-ssh --remove >/dev/null && [[ ! -e "$host" ]] && pass 'the SSH host is removed' || fail 'the SSH host stays'
else fail 'vault-ssh refused a VM with a normal network'; fi
print "\n$bad failed"
(( bad == 0 ))
