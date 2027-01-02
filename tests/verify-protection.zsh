#!/bin/zsh
# vault and ai-tmp with both switches, a fake Lima and a fake Apple container.
set -eu
export AI_VAULT_LIVE_SWITCH=off
unset http_proxy https_proxy HTTP_PROXY HTTPS_PROXY no_proxy NO_PROXY
source "${0:A:h:h}/shell/ai-sandbox.zsh"
_iterm_set_profile() { :; }
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
tmp="${tmp:A}"
mkdir -p "$tmp/project" "$tmp/bin" "$tmp/volume/lima/test-vm"
cd "$tmp/project"
git init -q
export PATH="$tmp/bin:$PATH" T="$tmp" AI_VAULT_ACTIVITY=off
export AI_VAULT_VOL="$tmp/volume" AI_VAULT_LIMA="$tmp/volume/lima" AI_VAULT_SETTINGS="$tmp/config/settings.json"
mkdir "$tmp/config"
switch() { print -r -- "{\"network_isolation\": $1, \"live_mount_guard\": $2}" > "$AI_VAULT_SETTINGS"; }
fail() { print -u2 "FAIL: $1"; cat "$T/calls" "$T/out" >&2; exit 1; }
[[ "$_ai_vault_offline_profile" == *'(remote ip "localhost:PORT")'* && "$_ai_vault_offline_profile" != *'localhost:*'* ]] ||
  { print -u2 'FAIL: the sandbox allows more than one port of the Mac'; exit 1; }
_ai_vault_offline_run() { print offline >> "$T/calls"; print -r -- "$1" > "$T/port"; shift; [[ -z "${SEAL_FAILS:-}" ]] && "$@"; }

cat > "$tmp/bin/limactl" <<'SH'
#!/bin/sh
[ "$1" = list ] || [ "$1" = --version ] || echo "$1 $2" >> "$T/calls"
case "$*" in *.ssh.localPort=*) echo "$*" | sed 's/.*localPort=\([0-9]*\).*/\1/' > "$T/ssh-port" ;; esac
case "$1 $2" in
  '--version ') echo 'limactl version 2.3.1' ;;
  'list -q') echo test-vm ;;
  'list -f') cat "$T/state" ;;
  'list --json') jq -nc --arg dir "$T/project" --arg state "$(cat "$T/state")" --argjson networks "${NETWORKS:-[]}" --argjson port "$(cat "$T/ssh-port" 2>/dev/null || echo 0)" '.config.ssh.localPort=$port | .name="test-vm" | .status=$state | .config.os="Linux" | .config.vmType="vz" |
      .config.networkOpts.hostLoopback=false | .config.networks=$networks | .config.mounts=[{location:$dir}]' ;;
  start*) [ -z "${LOOK:-}" ] || { echo Running > "$T/state"; python3 "$T/look" > "$T/booting"; }; echo Running > "$T/state"; echo "${HOST_PID}" > "$AI_VAULT_LIMA/test-vm/ha.pid" ;;
  'stop test-vm') [ -z "${STOP_HANGS:-}" ] || exec sleep 60; echo Stopped > "$T/state"; touch "$T/killed" ;;
  stop*) echo Stopped > "$T/state"; touch "$T/killed" ;;
  shell*) while [ "$1" != test-vm ]; do shift; done; shift; "$@" ;;
esac
SH
cat > "$tmp/bin/container" <<'SH'
#!/bin/sh
case "$1 $2" in
  'network inspect')
    [ "$3" = default ] || [ -f "$T/net" ] || { echo '[]'; exit 0; }
    jq -n --arg mode "${MODE:-hostOnly}" '[{configuration:{mode:$mode},status:{ipv4Gateway:"127.0.0.1",ipv4Subnet:"127.0.0.0/8"}}]' ;;
  'system status') [ -z "${SERVICE_OFF:-}" ] || exit 1 ;;
  'list --format') [ -z "${SERVICE_OFF:-}" ] || sleep 60; [ -z "${BOXES_FAIL:-}" ] || exit 1; cat "$T/boxes" 2>/dev/null || echo '[]' ;;
  'network create') echo "$*" >> "$T/calls"; [ -z "${OLD_MACOS:-}" ] && touch "$T/net" ;;
  run*) echo "$*" >> "$T/calls"; while [ "$1" != ai-ephemeral ]; do shift; done; shift; "$@" ;;
  kill*) echo "kill" >> "$T/calls"; touch "$T/killed" ;;
esac
SH
print '#!/bin/sh\nexec sleep 30' > "$tmp/bin/ssh"
chmod +x "$tmp/bin/"*
sleep 300 & export HOST_PID=$!
trap 'kill $HOST_PID 2>/dev/null; rm -rf "$tmp"' EXIT
plant='touch .git/hooks/post-merge; i=0; while [ ! -f "$T/killed" ] && [ $i -lt 100 ]; do sleep 0.1; i=$((i+1)); done; [ -f "$T/killed" ]'
reset() { echo Stopped > "$T/state"; : > "$T/calls"; : > "$T/out"; rm -f "$T/killed" .git/hooks/post-merge "$AI_VAULT_LIMA/test-vm/ai-vault-offline"; }
run() { vault --name test-vm --no-proxy "$@" > "$T/out" 2>&1; }

reset  # no settings file
run true || fail 'defaults'
[[ "$(cat "$T/calls")" == $'edit test-vm\nstart test-vm\nshell --workdir' ]] || fail 'defaults changed'
print 'PASS: without switches nothing changes'

switch true false; reset
run true || fail 'isolated start'
grep -qx offline "$T/calls" || fail 'start was not isolated'
[[ "$(<"$T/port")" == <1024-65535> && "$(<"$T/port")" == "$(<"$T/ssh-port")" ]] || fail 'the sandbox allows another port than the SSH port of the VM'
run true || fail 'second session in an isolated VM'
kill $HOST_PID; sleep 300 & export HOST_PID=$!
echo $HOST_PID > "$AI_VAULT_LIMA/test-vm/ha.pid"  # started again, by something else
if run true; then fail 'open VM accepted'; fi
grep -q 'was started without it' "$T/out" || fail 'no explanation'
reset
if NETWORKS='[{"vzNAT":true}]' run true; then fail 'second network accepted'; fi
! grep -q '^start' "$T/calls" || fail 'started with a second network'
switch false false; reset
run true || fail 'open start after a sealed one'
[[ "$(<"$T/ssh-port")" == 0 ]] || fail 'the SSH port stays fixed without a seal'
switch true false
print 'PASS: isolated start, running open VM refused, other networks refused'

# The default: sealed from the start, also while isolation is off.
unset AI_VAULT_LIVE_SWITCH
switch false false; reset
run sh -c 'curl -sm 5 http://127.0.0.2:9/' || fail 'live switching'
grep -qx offline "$T/calls" || fail 'the VM is not sealed'
grep -q '^ai-vault allows only public' "$T/out" || fail 'the gate is not open while isolation is off'
switch true false
run sh -c 'curl -sm 5 http://127.0.0.2:9/' || fail 'sealed VM refused after switching on'
grep -q '^Network isolation is on' "$T/out" || fail 'the gate did not close'
! grep -q '^stop' "$T/calls" || fail 'the VM was restarted'
switch false false; reset
NETWORKS='[{"vzNAT":true}]' run true || fail 'a VM with its own network does not start while isolation is off'
[[ "$(tail -2 "$T/calls")" == $'start test-vm\nshell --workdir' ]] && ! grep -q offline "$T/calls" || fail 'fallback'
run true || fail 'running open VM refused although isolation is off'
reset; echo 0 > "$T/ssh-port"
SEAL_FAILS=1 run true || fail 'no normal start after a failed sealed one'
grep -qx offline "$T/calls" && grep -q '^start' "$T/calls" || fail 'the fallback was not tested'
[[ "$(<"$T/ssh-port")" == 0 ]] || fail 'the SSH port stays fixed after a failed sealed start'
reset
ai-tmp --no-proxy shell -c true > "$T/out" 2>&1 || fail 'ai-tmp'
grep -q -- '--network ai-vault-isolated' "$T/calls" || fail 'ai-tmp is not sealed'
reset; rm -f "$T/net"
OLD_MACOS=1 ai-tmp --no-proxy shell -c true > "$T/out" 2>&1 || fail 'ai-tmp needs macOS 26 although isolation is off'
grep -q -- '--dns-option no-aaaa' "$T/calls" || fail 'ai-tmp fallback'
export AI_VAULT_LIVE_SWITCH=off
print 'PASS: live switching works in a VM that was started with isolation off'

print '{' > "$AI_VAULT_SETTINGS"; reset
if run true || ai-tmp --no-proxy shell > "$T/out" 2>&1; then fail 'damaged switches ignored'; fi
[[ ! -s "$T/calls" ]] || fail 'something started'
print 'PASS: damaged switches refuse vault and ai-tmp'

# Nothing may be created before the request is checked, and a stopped service never counts as ready.
unset AI_VAULT_LIVE_SWITCH; switch false false; reset; rm -f "$T/net"
if ai-tmp . --copy --no-proxy shell > "$T/out" 2>&1; then fail 'live mount and copy together'; fi
if (cd "$tmp/config" && ai-tmp . --no-proxy shell > "$T/out" 2>&1); then fail 'refused folder'; fi
[[ ! -s "$T/calls" ]] || fail 'the network was created before the request was checked'
SERVICE_OFF=1 ai-tmp --no-proxy shell -c true > "$T/out" 2>&1 || fail 'ai-tmp without the service'
grep -q -- '--dns-option no-aaaa' "$T/calls" && ! grep -q 'network create' "$T/calls" || fail 'sealed without the service'
switch true false; reset
if SERVICE_OFF=1 ai-tmp --no-proxy shell -c true > "$T/out" 2>&1; then fail 'isolated without the service'; fi
grep -q 'container system start' "$T/out" && [[ ! -s "$T/calls" ]] || fail 'no hint to start the service'

# Scripts with "set -e": a program that has already ended must not cut the clean-up short.
cat > "$T/strict" <<'SH'
set -e
source "$1"
_iterm_set_profile() { :; }
_ai_vault_offline_run() { shift; "$@"; }
kill() {
  if [[ "$1" == -0 ]]; then builtin kill "$@"; return; fi
  print -r -- "$*" >> "$T/killed-pids"; builtin kill "$@"; return 1
}
_ai_vault_guard_start() { return 1; }  # the longest way out: everything already runs
rc=0
"${(@)argv[2,-1]}" || rc=$?
print "end $rc"
(( ! ${STRICT_LAST:-0} )) || { "${(@)argv[2,-1]}"; print 'not reached'; }
SH
export TMPDIR="$T/private"; mkdir "$TMPDIR"
switch false true
for command in 'vault --name test-vm --no-proxy true' 'ai-tmp . --no-proxy shell -c true'; do
  for last in 0 1; do  # 1: not in a condition, where "set -e" counts
    reset; : > "$T/killed-pids"
    STRICT_LAST=$last zsh "$T/strict" "$AI_VAULT_HOME/shell/ai-sandbox.zsh" ${=command} > "$T/out" 2>&1 || true
    grep -qx 'end 1' "$T/out" && ! grep -q 'not reached' "$T/out" || fail "$command under set -e"
    [[ "$(wc -l < "$T/killed-pids")" -gt 0 ]] || fail "$command: nothing was running, so nothing was tested"
    [[ -z "$(ls -A "$TMPDIR")" ]] || fail "$command left files behind under set -e: $(ls -A "$TMPDIR")"
    [[ -z "$(ls -A "$AI_VAULT_LIMA/test-vm/ai-vault-sessions" 2>/dev/null)" ]] || fail "$command left its session record"
  done
done
unset TMPDIR; rm -f "$T/net"
export AI_VAULT_LIVE_SWITCH=off
print 'PASS: ai-tmp checks before it creates, needs the service, and clean-up is complete under set -e'

switch false true; reset
run sh -c "$plant" || fail 'the VM was not stopped while the hook was there'
grep -q 'LIVE-MOUNT GUARD' "$T/out" && grep -q post-merge "$T/out" || fail 'no report'
reset
run true || fail 'quiet guarded session'
[[ "$(tail -1 "$T/calls")" == 'stop test-vm' ]] || fail 'VM still runs after its last session'
! grep -q 'LIVE-MOUNT GUARD' "$T/out" || fail 'false alarm'
reset
mkdir -p "$AI_VAULT_LIMA/test-vm/ai-vault-sessions"; touch "$AI_VAULT_LIMA/test-vm/ai-vault-sessions/$HOST_PID"
run true || fail 'shared VM'
! grep -q '^stop' "$T/calls" || fail 'stopped a VM that another session uses'
rm "$AI_VAULT_LIMA/test-vm/ai-vault-sessions/$HOST_PID"
reset; SECONDS=0
STOP_HANGS=1 run touch .git/hooks/post-merge || true  # the guard sees it while the ended session stops the VM
grep -q 'LIVE-MOUNT GUARD' "$T/out" && ! grep -q 'did not stop' "$T/out" && (( SECONDS < 20 )) || fail "two stops at once, $SECONDS s"
print 'PASS: a planted hook stops the VM during the session, the last session stops it too, also at the same moment'

reset
ai-tmp . --no-proxy shell -c "$plant" > "$T/out" 2>&1 || fail 'the container was not killed'
grep -q 'LIVE-MOUNT GUARD' "$T/out" || fail 'no report for ai-tmp'
switch true false; reset
ai-tmp --no-proxy shell -c true > "$T/out" 2>&1 || fail 'isolated ai-tmp'
grep -q 'network create --internal ai-vault-isolated' "$T/calls" && grep -q -- '--network ai-vault-isolated --no-dns' "$T/calls" || fail 'network'
reset
if MODE=nat ai-tmp --no-proxy shell -c true > "$T/out" 2>&1; then fail 'open network accepted'; fi
rm "$T/net"
if OLD_MACOS=1 ai-tmp --no-proxy shell -c true > "$T/out" 2>&1; then fail 'missing network accepted'; fi
! grep -q '^run' "$T/calls" || fail 'container started without isolation'
print 'PASS: ai-tmp guard, host-only network, and refusal without one'

# What the Protection page says about machines that already run.
cat > "$tmp/look" <<PY
import importlib.util, json, os, sys
sys.dont_write_bytecode = True
sys.path.insert(0, "$AI_VAULT_HOME/bin")
spec = importlib.util.spec_from_file_location("ui", "$AI_VAULT_HOME/bin/ai-vault-ui.py")
ui = importlib.util.module_from_spec(spec); spec.loader.exec_module(ui)
found = ui.Machines(os.environ["AI_VAULT_VOL"], os.environ["AI_VAULT_LIMA"]).mismatches(ui.ai_vault_actions.read_protection(), False)
print(" ".join(f"{k}:" + ("unknown" if v["unknown"] else "+".join(o["name"] for o in v["different"]) + "/" + "+".join(v["starting"]) + ("~" + "+".join(v["gated"]) if v["gated"] else "")) for k, v in found.items()))
PY
look() { python3 "$tmp/look"; }
expect() { [[ "$2" == "$3" ]] || { print -u2 "FAIL: $1: got '$2', expected '$3'"; exit 1; }; }
rm -rf "$AI_VAULT_LIMA/test-vm/ai-vault-sessions"
switch false false; reset
run true || fail 'open VM'
expect 'switches off, open VM' "$(look)" 'network_isolation:/ live_mount_guard:/'
switch true true
expect 'VM from before the switch' "$(look)" 'network_isolation:test-vm/ live_mount_guard:test-vm/'
reset
expect 'stopped VM' "$(look)" 'network_isolation:/ live_mount_guard:/'
LOOK=1 run python3 "$tmp/look" || fail 'protected session'
expect 'while it boots' "$(cat "$T/booting")" 'network_isolation:/test-vm live_mount_guard:/test-vm'
expect 'in a protected session' "$(tail -1 <(grep network_isolation "$T/out"))" 'network_isolation:/ live_mount_guard:/'
switch true true
# The fake guest runs on this machine, so the gate address works without a tunnel.
cat > "$tmp/flip" <<SH
set -eu
gate() { curl -sm 5 http://127.0.0.2:9/ ; }
flip() { printf '{"network_isolation": %s, "live_mount_guard": %s, "network_isolation_changed": %s}' "\$1" "\$1" "\$(date +%s)" > "$AI_VAULT_SETTINGS.new"; mv "$AI_VAULT_SETTINGS.new" "$AI_VAULT_SETTINGS"; sleep 1.5; }
echo "closed: \$(gate)"; flip false
echo "open: \$(gate)"; echo "page: \$(python3 "$tmp/look")"; touch .git/hooks/post-merge; sleep 2; echo "guard rests"
flip true; echo "closed again: \$(gate)"
echo "page after: \$(python3 "$tmp/look")"
SH

run sh "$tmp/flip" || fail 'switching during a session'
grep -q '^closed: Network isolation is on' "$T/out" && grep -q '^open: ai-vault allows only public' "$T/out" &&
  grep -q '^closed again: Network isolation is on' "$T/out" || fail 'the gate does not follow the switch'
grep -q '^guard rests' "$T/out" || fail 'the guard does not follow the switch'
expect 'page after switching off' "$(sed -n 's/^page: //p' "$T/out")" 'network_isolation:/~test-vm live_mount_guard:/'
expect 'page after switching on again' "$(sed -n 's/^page after: //p' "$T/out")" 'network_isolation:/~test-vm live_mount_guard:/'
print 'PASS: both switches work in the running session'
switch true true
reset
box() { print -r -- "[{\"configuration\":{\"id\":\"$1\",\"image\":{\"reference\":\"docker.io/library/ai-ephemeral:latest\"},\"mounts\":[{\"source\":\"/p\"}],\"labels\":$2}}]" > "$T/boxes"; }
box old '{}'
expect 'container of an older version' "$(look)" 'network_isolation:old/ live_mount_guard:old/'
box new '{"ai-vault.isolated":"1","ai-vault.guard":"1"}'
expect 'protected container' "$(look)" 'network_isolation:/ live_mount_guard:/'
switch false false
expect 'protected container, switched off' "$(look)" 'network_isolation:new/ live_mount_guard:/'
box new '{"ai-vault.isolated":"1","ai-vault.guard":"1","ai-vault.gate":"1"}'
expect 'container with a gate, switched off' "$(look)" 'network_isolation:/~new live_mount_guard:/'
switch true true
expect 'no answer' "$(BOXES_FAIL=1 look)" 'network_isolation:unknown live_mount_guard:unknown'
expect 'service off' "$(SERVICE_OFF=1 look)" 'network_isolation:/ live_mount_guard:/'
rm "$T/boxes"
print 'PASS: the page tells protected, unprotected, starting and unknown machines apart'
if (cd "$tmp/config" && _ai_vault_check_safe_dir "$PWD" test live 2>/dev/null); then fail 'switches exposed'; fi
ln -s "$tmp/config/settings.json" "$tmp/project/settings-link"
if (AI_VAULT_SETTINGS="$tmp/project/settings-link"; _ai_vault_check_safe_dir "$tmp/project" test live 2>/dev/null); then fail 'a link to the switches exposed'; fi
rm "$tmp/project/settings-link"
print 'PASS: the folder with the switches, and links to them, are never exposed'
