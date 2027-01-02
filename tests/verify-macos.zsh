#!/bin/zsh
export AI_VAULT_LIVE_SWITCH=off AI_VAULT_SETTINGS=/nonexistent/settings.json  # not the settings of this Mac
set -eu
source "${0:A:h:h}/shell/ai-sandbox.zsh"
tmp=$(mktemp -d)
tmp=${tmp:A}
trap 'rm -rf "$tmp"' EXIT
export AI_VAULT_VOL="$tmp/volume" AI_VAULT_LIMA="$tmp/volume/lima" AI_VAULT_MODE=project
export LAB="$tmp" GUEST_HOME="/Users/Test User" GUEST_OS=Darwin
mkdir -p "$tmp/project" "$tmp/volume/lima" "$tmp/guest"
cd "$tmp/project"
print original > file
_iterm_set_profile() { :; }
_ai_vault_ensure_unlocked() { print unlock >> "$tmp/calls"; }
reject() { if "$@" >/dev/null 2>&1; then print -u2 "Unexpected success: $*"; exit 1; fi; }
reject_with() {
  local expected=$1
  shift
  if "$@" >/dev/null 2>"$tmp/error" || ! grep -Fq -- "$expected" "$tmp/error"; then
    print -u2 "Expected '$expected' on stderr from $*"; cat "$tmp/error" >&2; exit 1
  fi
}
cat > "$tmp/sw_vers" <<'SH'
#!/bin/sh
echo 27.2
SH
cat > "$tmp/limactl" <<'SH'
#!/bin/sh
echo "$*" >> "$LAB/calls"
base=vault-base-macos
case "$1 $2" in
 '--version '*) echo 'limactl version 2.3.1';;
 'list -q') ls -1 "$LIMA_HOME";;
 'list -f') cat "$LIMA_HOME/$4/status";;
 'list --json')
  jq -nc --arg os "$GUEST_OS" --arg home "$GUEST_HOME" --argjson mounts "${MOUNTS:-null}" \
    --arg st "$(cat "$LIMA_HOME/$3/status")" '{status:$st,config:{os:$os,plain:true,vmType:"vz",user:{home:$home},networkOpts:{hostLoopback:false},mounts:$mounts}}';;
 "shell $base")
  test ! -f "$LAB/unprepared" || exit 1
  # Run the actual readiness body with a synthetic home and tools.
  HOME="$LAB/guest" zsh -fc '
    xcodebuild() { :; }
    xcrun() { echo "iOS 26"; }
    codex() { :; }
    claude() { :; }
    security() {
      if [[ $1 == find-identity ]]; then echo "0 valid identities found"; return; fi
      [[ "$*" == "find-generic-password -s Claude Code-credentials" ]] || return 2
      return "${KEYCHAIN_RC:-44}"
    }
  '"$5";;
 'shell --workdir') test "$3" = "$GUEST_HOME/workspace";;
 'shell '*)
  test "$7" = "$GUEST_HOME/workspace" && test -z "$8" || exit 1
  bash -c "$5" _ "$LAB/guest/workspace" "";;
 'start --yes') mkdir -p "$LIMA_HOME/$base"; echo Running > "$LIMA_HOME/$base/status";;
 'start '*) echo Running > "$LIMA_HOME/$2/status";;
 'stop '*) echo Stopped > "$LIMA_HOME/$2/status";;
 'clone '*) mkdir "$LIMA_HOME/$3"; touch "$LIMA_HOME/$3/ssh.config"; echo Stopped > "$LIMA_HOME/$3/status";;
 'edit '*|'delete '*) ;;
 *) exit 1;;
esac
SH
chmod +x "$tmp/limactl" "$tmp/sw_vers"
export PATH="$tmp:$PATH"
AI_VAULT_RSYNC=$("$AI_VAULT_HOME/bin/ai-sandbox" rsync-path)
_ai_vault_rsync() {
  local -a args=("$@")
  local i
  for (( i=1; i<=${#args}; i++ )); do
    if [[ ${args[i]} == lima-*:* ]]; then
      [[ ${args[i]} == "lima-$vm:$GUEST_HOME/workspace/" ]] || return 1
      args[i]="$tmp/guest/workspace/"
    fi
  done
  "$AI_VAULT_RSYNC" "${args[@]}"
}
for cmd in vault vault-pull vault-stop vault-rm vault-init-base oc; do
  reject "$cmd" --os other
  reject "$cmd" --os
done
reject_with "--os macos" oc --os=macos
reject_with "--name" oc --name
reject_with "--os" oc --os
for cmd in vault-stop vault-rm; do
  reject_with "Usage:" "$cmd" --unknown
  reject_with "Usage:" "$cmd" first second
done
for cmd in vault-pull vault-stop vault-rm; do
  AI_VAULT_MODE=shared reject_with "shared" "$cmd" --os macos
done
reject vault --os macos --shared
reject vault --os macos --rebind
AI_VAULT_MODE=shared reject vault --os macos
[[ ! -e "$tmp/calls" ]]
[[ $(_ai_vault_project linux) == "$("$AI_VAULT_HOME/bin/ai-sandbox" vm-name "$PWD")" ]]
vm=$(_ai_vault_project macos)
[[ "$vm" == m-* && "$vm" == "m-${${$(_ai_vault_project linux)}#p-}" ]]
base="$AI_VAULT_LIMA/vault-base-macos"
printf '#!/bin/sh\nexit 0\n' > "$tmp/container"
chmod +x "$tmp/container"
vault-upgrade > "$tmp/upgrade"
if grep -q 'macOS' "$tmp/upgrade"; then exit 1; fi
vault-upgrade --os macos | grep -q 'Skipping macOS'
vault-init-base --os macos
vault-upgrade | grep 'Skipping macOS' >/dev/null
grep -q -- '--plain --mount-none --cpus=4 --memory=16 --disk=120' "$tmp/calls"
print Stopped > "$base/status"
reject vault --os macos --no-proxy
if grep -E '^(clone|stop) ' "$tmp/calls"; then print -u2 'Unexpected clone or stop'; exit 1; fi
print 'PASS: stopped base without .ready cannot be cloned'
print Running > "$base/status"
touch "$base/.ready"
reject vault --os macos --no-proxy
if grep -E '^(clone|stop) ' "$tmp/calls"; then print -u2 'Unexpected clone or stop'; exit 1; fi
print 'PASS: running base with .ready cannot be cloned'
MOUNTS='[{"location":"/tmp"}]' reject_with "configuration" vault-init-base --os macos
[[ ! -e "$base/.ready" ]]
print 'PASS: mounted base rejected and stale readiness cleared'
KEYCHAIN_RC=0 reject_with "Claude" vault-init-base --os macos
KEYCHAIN_RC=1 reject_with "Keychain" vault-init-base --os macos
[[ ! -e "$base/.ready" ]]
print 'PASS: Claude entry and Keychain lookup failure block readiness'
vault-init-base --os macos
[[ -f "$base/.ready" ]]
touch "$tmp/unprepared"
reject vault-init-base --os macos
[[ ! -e "$base/.ready" ]]
unlink "$tmp/unprepared"
vault-init-base --os macos
vault --os macos --no-proxy codex
print agent > "$tmp/guest/workspace/file"
oc --os macos --no-proxy
grep -q 'opencode' "$tmp/calls"
[[ "$(cat "$tmp/guest/workspace/file")" == agent ]]
grep -Fxq "clone vault-base-macos $vm --mount-none --start=false" "$tmp/calls"
if grep -Eq 'rosetta|sudo |apt-get|snap | /workspace' "$tmp/calls"; then exit 1; fi
MOUNTS='[{},{"location":"/tmp"}]' reject vault --os macos --no-proxy
GUEST_OS=Linux reject vault --os macos --name "$vm" --no-proxy
reject vault --name "$vm" --no-proxy
reject vault --os linux --name "$vm" --no-proxy
reject vault-stop --os linux "$vm"
reject vault-rm --os linux "$vm"
reject vault-pull --os linux --name "$vm" "$tmp/wrong"
GUEST_HOME=relative reject vault --os macos --no-proxy
GUEST_HOME=/Users/Other reject vault-pull --os macos "$tmp/wrong"
vault-pull --os macos "$tmp/stage"
: > "$tmp/calls"
vault-pull --apply "$tmp/stage"
[[ ! -s "$tmp/calls" && $(cat file) == agent ]]
if [[ ${1:-} == --refresh ]]; then
  print archive > "$tmp/guest/workspace/new"
  vault --os macos --refresh-copy --no-proxy
  [[ -f "$tmp/guest/workspace/file" && ! -e "$tmp/guest/workspace/new" ]]
  backups=("$tmp"/guest/workspace-backup.*/workspace/new)
  [[ $(cat "$backups[1]") == archive ]]
  print 'PASS: confirmed refresh archives guest home workspace'
fi
vault-stop --os macos
vault-rm --os macos
grep -Fxq "delete $vm" "$tmp/calls"
print 'PASS: macOS selection, base readiness, copy-only, reconnect, pull, offline apply and lifecycle'
