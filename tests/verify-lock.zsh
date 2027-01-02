#!/bin/zsh
export AI_VAULT_LIVE_SWITCH=off AI_VAULT_SETTINGS=/nonexistent/settings.json  # not the settings of this Mac
set -eu
source "${0:A:h:h}/shell/ai-sandbox.zsh"
AI_VAULT_VOL=$(mktemp -d)
trap 'rm -rf "$AI_VAULT_VOL"' EXIT
AI_VAULT_LIMA="$AI_VAULT_VOL"
integer ejected=0 stopped=0
scenario=ok
limactl() {
  if [[ "$1 $2" == 'list -q' ]]; then
    [[ "$scenario" != list-fail ]] || return 1
    print test-vm
  elif [[ "$1" == list ]]; then
    if [[ "$scenario" == unknown ]]; then print Broken
    elif (( stopped )) && [[ "$scenario" != still-running ]]; then print Stopped
    else print Running; fi
  elif [[ "$1" == stop ]]; then
    [[ "$scenario" != stop-fail ]] || return 1
    stopped=1
  else return 1; fi
}
diskutil() { ejected=1; [[ "$scenario" != eject-fail ]]; }
for scenario in list-fail stop-fail still-running unknown; do
  ejected=0 stopped=0
  if vault-lock; then print -u2 "Unexpected success: $scenario"; exit 1; fi
  (( ejected == 0 )) || exit 1
done
scenario=ok stopped=0
vault-lock
(( ejected == 1 ))
scenario=eject-fail stopped=0
if vault-lock; then print -u2 'Unexpected success on eject failure'; exit 1; fi
print 'PASS: lock refuses enumeration/stop/state failures; ejects after verified stop'

integer second_stopped=0
limactl() {
  if [[ "$1 $2" == 'list -q' ]]; then
    print -l p-broken m-running
  elif [[ "$1" == list ]]; then
    if [[ "$4" == p-broken ]]; then print Broken
    elif (( second_stopped )); then print Stopped
    else print Running; fi
  elif [[ "$1" == stop && "$2" == m-running ]]; then
    second_stopped=1
  else return 1; fi
}
ejected=0
if vault-lock; then exit 1; fi
(( second_stopped == 1 && ejected == 0 ))
print 'PASS: a broken first VM does not prevent stopping the second VM'

integer locked_once=0
vault_rc=0
session_vm=""
functions[real_vault]=$functions[vault]
vault() { _AI_VAULT_LAST_VM="$session_vm"; return $vault_rc; }
vault-lock() { locked_once=1; return 0; }
limactl() { return 0; }

# Only the help of vault itself skips the lock, not -h or --help of the guest command. Each case is also
# given to the real vault, so its option parser and the one of vault-once cannot drift apart.
once_help() {  # expected lock (0/1), then the arguments
  local expected=$1 output help=1; shift
  locked_once=0
  vault-once "$@"
  (( locked_once == expected )) || { print -u2 "vault-once $*: locked=$locked_once"; exit 1; }
  output=$(_ai_vault_check_safe_dir() { return 1; }; real_vault "$@" 2>/dev/null) || true
  [[ "$output" == 'Usage: vault [options]'* ]] || help=0
  (( help != expected )) || { print -u2 "vault $*: help=$help"; exit 1; }
}
vault_rc=0
once_help 0 --help
once_help 0 -h
once_help 0 --copy --refresh-copy --shared --project --rebind --no-proxy --help
once_help 0 --os linux --name worker --github owner/repo --service jira -h
once_help 0 --name df -h
once_help 1 df -h
once_help 1 mysql -h db.local
once_help 1 npm test --help
once_help 1 --name worker df -h
once_help 1 --os linux --github owner/repo --service jira df --help
once_help 1 -- --help
once_help 1 --copy -- -h
once_help 1 --name -h
once_help 1 --name --help
once_help 1 --name '' -h
once_help 1 --os windows -h
once_help 1 --github -h
once_help 1 --service --help
once_help 1 --unknown --help
once_help 1 --name
once_help 1

# vault-once preserves non-zero vault exit status even when vault-lock succeeds
locked_once=0 vault_rc=7
rc=0
vault-once || rc=$?
(( rc == 7 && locked_once == 1 ))

# After the session, only VMs other than its own keep the vault unlocked.
typeset -A vms=()
list_ok=1
limactl() {
  if [[ "$1 $2" == 'list -q' ]]; then (( list_ok )) || return 1; print -l -- ${(k)vms}
  elif [[ "$1 $2" == 'list -f' ]]; then [[ $vms[$4] != unreadable ]] || return 1; print -r -- "$vms[$4]"
  else print -u2 "Unexpected: limactl $*"; exit 1; fi
}
once_session() {  # expected lock (0/1), expected exit status
  locked_once=0 rc=0
  vault-once 2>/dev/null || rc=$?
  (( locked_once == $1 && rc == $2 )) || { print -u2 "locked=$locked_once rc=$rc, expected $1 $2"; exit 1; }
}
session_vm=own-vm vault_rc=0
vms=(own-vm Running vault-base Stopped)
once_session 1 0
vault_rc=7
once_session 1 7
vms[other-vm]=Running
once_session 0 7
vault_rc=0
once_session 0 0
# Another VM that stopped or started during the session: only the state afterwards counts.
vault() { _AI_VAULT_LAST_VM="$session_vm"; vms[other-vm]=$other_after; return $vault_rc; }
vms[other-vm]=Running other_after=Stopped
once_session 1 0
vms[other-vm]=Stopped other_after=Running
once_session 0 0
# vault stopped before it used a VM: the running one belongs to another session.
vms=(own-vm Running) session_vm="" other_after=Stopped vault_rc=1
once_session 0 1
# Not knowing what runs is not the same as nothing running.
session_vm=own-vm other_after=unreadable vault_rc=0
once_session 0 1
other_after=Running list_ok=0
once_session 0 1
vault_rc=7
once_session 0 7

# The real vault names the VM it uses, and none when it refuses a VM that runs for another session.
(
  AI_VAULT_HOME="$AI_VAULT_VOL/home"
  _ai_vault_check_safe_dir() { :; }
  _ai_vault_project() { print -r -- "p-project-$1"; }
  _ai_vault_workspace() { print /workspace; }
  _ai_vault_network_ready() { :; }
  _ai_vault_copy_workspace() { return 1; }  # far enough: the VM is running now
  jq() { print -r -- "$mount"; }
  grep() { :; }
  limactl() { [[ "$1 $2" != 'list -f' ]] || print Running; }
  mkdir -p "$AI_VAULT_HOME/bin"
  trap 'rm -rf "$AI_VAULT_HOME"' EXIT
  print '#!/bin/sh' > "$AI_VAULT_HOME/bin/ai-sandbox"
  chmod +x "$AI_VAULT_HOME/bin/ai-sandbox"
  AI_VAULT_MODE=project mount=""
  uses() {
    local expected=$1; shift
    real_vault "$@" >/dev/null 2>&1 || true
    [[ "$_AI_VAULT_LAST_VM" == "$expected" ]] || { print -u2 "vault $*: '$_AI_VAULT_LAST_VM'"; exit 1; }
  }
  uses p-project-linux --copy
  uses p-project-macos --os macos
  uses worker-2 --copy --name worker-2
  uses vault --copy --shared
  uses '' --help
  mount=/another/project
  uses '' --copy
)

# _ai_vault_rsync_rsh safely quotes paths containing quotes and spaces
rsh=$(_ai_vault_rsync_rsh "/tmp/it's \"quoted\" \$dir/ssh.config")
[[ "$rsh" == "ssh -F '/tmp/it'\"'\"'s \"quoted\" \$dir/ssh.config'" ]]
print 'PASS: vault-once guards --help/other VMs/exit code and rsync -e quotes safely'
