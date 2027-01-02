#!/bin/zsh
# Both protection switches against a real Lima VM and a real Apple container. Needs an unlocked vault.
# It uses its own project, VM and settings file, and removes them at the end. Your switches stay as they are.
root="${0:A:h:h}"
source "$root/shell/ai-sandbox.zsh"
integer bad=0 skipped=0
pass() { print "PASS: $1"; }
fail() { print "FAIL: $1"; bad+=1; }
skip() { print "SKIP: $1"; skipped+=1; }

print "macOS $(sw_vers -productVersion), $(limactl --version 2>&1), $(container --version 2>&1 | head -1)"
if [[ ! -d "$AI_VAULT_VOL" ]]; then print "The vault is locked. Unlock it, then run this again."; exit 2; fi

project="$(mktemp -d "$HOME/tmp-ai-protection.XXXXXX")" || exit 1
project="${project:A}"
export AI_VAULT_SETTINGS="$(mktemp -d)/settings.json" AI_VAULT_ACTIVITY=off AI_VAULT_MODE=project AI_VAULT_LIVE_SWITCH=off  # some checks need an open network
export AI_PROXY_KEY_ANTHROPIC_API_KEY=test-key-that-is-not-real
vm="$("$root/bin/ai-sandbox" vm-name "$project")"
cleanup() {
  [[ -z "${listener:-}" ]] || kill "$listener" 2>/dev/null
  LIMA_HOME="$AI_VAULT_LIMA" limactl stop --force "$vm" >/dev/null 2>&1
  LIMA_HOME="$AI_VAULT_LIMA" limactl delete --force "$vm" >/dev/null 2>&1
  rm -rf "$project" "${AI_VAULT_SETTINGS:h}"
}
trap cleanup EXIT
[[ "$vm" == p-* ]] || { print "No VM name."; exit 1; }  # never delete another VM
trap 'exit 130' INT TERM
cd "$project" && git init -q
switch() { print -r -- "{\"network_isolation\": $1, \"live_mount_guard\": $2}" > "$AI_VAULT_SETTINGS"; }
vm_status() { LIMA_HOME="$AI_VAULT_LIMA" limactl list -f '{{.Status}}' "$vm" 2>/dev/null; }
router="$(route -n get default 2>/dev/null | awk '/gateway:/{print $2}')"
# A program on the Mac that listens on all addresses, like SSH or file sharing do.
mac="$(ipconfig getifaddr "$(route -n get default 2>/dev/null | awk '/interface:/{print $2}')")"
listener=""
if [[ -n "$mac" ]]; then
  python3 -I -c 'import socket, time; s = socket.socket(); s.bind(("0.0.0.0", 0)); s.listen(20); print(s.getsockname()[1], flush=True); time.sleep(3600)' > "$project/mac-port" &
  listener=$!
  for (( i = 0; i < 50; i++ )); do [[ ! -s "$project/mac-port" ]] || break; sleep 0.1; done
  mac="$mac/$(<"$project/mac-port")"
fi

# Each line is "name OPEN" or "name closed". The same probe runs with the switch off, to show that it can say OPEN.
cat > probe.sh <<'SH'
say() { if [ "$1" = 0 ]; then echo "$2 OPEN"; else echo "$2 closed"; fi; }
query='\xab\xcd\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x07example\x03com\x00\x00\x01\x00\x01'
dns() { timeout 6 bash -c "exec 3<>/dev/udp/$1/53 && printf '$query' >&3 && [ \$(head -c 40 <&3 | wc -c) -ge 40 ]" 2>/dev/null; }
# Straight out, not through the web gate: this tests the seal itself.
curl -s --noproxy '*' -m 8 -o /dev/null https://example.com; say $? web-by-name
curl -sk --noproxy '*' -m 8 -o /dev/null https://1.1.1.1; say $? web-by-address
timeout 8 getent ahosts example.com >/dev/null; say $? name-lookup
dns 8.8.8.8; say $? dns-direct
gateway=$(ip route 2>/dev/null | awk '/^default/{print $3; exit}')
[ -n "$gateway" ] || gateway=$(awk '$2=="00000000"{h=$3; printf "%d.%d.%d.%d", "0x" substr(h,7,2), "0x" substr(h,5,2), "0x" substr(h,3,2), "0x" substr(h,1,2); exit}' /proc/net/route)
[ -z "$gateway" ] || { dns "$gateway"; say $? dns-gateway; }
if [ -n "$1" ]; then
  open=1
  for port in 80 443 53; do timeout 4 bash -c "exec 3<>/dev/tcp/$1/$port" 2>/dev/null && open=0; done
  say $open lan-router
fi
if [ -n "$2" ]; then timeout 4 bash -c "exec 3<>/dev/tcp/$2" 2>/dev/null; say $? mac-itself; fi
base="${ANTHROPIC_BASE_URL%/anthropic}"
curl -fs -m 8 -H "x-api-key: ${ANTHROPIC_API_KEY:-}" "$base/_health" | grep -q ok; say $? ai-proxy
SH
judge() {  # $1 title, $2 output of the isolated probe, $3 output of the open probe
  local name line
  local -a lines=("${(@f)2}")
  print -- "--- $1, switch off:"; print -r -- "$3"
  print -- "--- $1, switch on:";  print -r -- "$2"
  for name in web-by-name web-by-address name-lookup dns-direct dns-gateway lan-router mac-itself; do
    line=${(M)lines:#$name *}  # unquoted: quotes would match the whole list as one line
    if [[ -z "$line" ]]; then skip "$1: $name was not tested"; continue; fi
    if [[ "$line" == *OPEN ]]; then fail "$1: $name is still open"
    elif [[ "$3" == *"$name OPEN"* ]]; then pass "$1: $name is blocked"
    else skip "$1: $name was already closed with the switch off, so this proves nothing"; fi
  done
  [[ "$2" == *'ai-proxy OPEN'* ]] && pass "$1: ai-proxy still works" || fail "$1: ai-proxy is not reachable"
}

# The machines that the Protection page would list as unprotected. $1 network_isolation or live_mount_guard
listed() {
  python3 -I - "$root" "$1" <<'PY'
import importlib.util, os, sys
sys.dont_write_bytecode = True
root, switch = sys.argv[1:]
sys.path.insert(0, root + "/bin")
spec = importlib.util.spec_from_file_location("ui", root + "/bin/ai-vault-ui.py")
ui = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ui)
found = ui.Machines(os.environ["AI_VAULT_VOL"], os.environ["AI_VAULT_LIMA"]).mismatches(ui.ai_vault_actions.read_protection(), False)[switch]
print("unknown: " + ", ".join(found["unknown"]) if found["unknown"] else " ".join(["checked"] + [vm["name"] for vm in found["different"]]))
PY
}
page() {  # $1 yes or no, $2 name, $3 switch, $4 title
  local now="$(listed $3)" shown=no
  [[ "$now" != *"$2"* ]] || shown=yes
  [[ "$now" == checked* && $shown == $1 ]] && pass "page: $4" || fail "page: $4 (got '$now')"
}

# Turn the switch off and on while one session runs. The session and this script talk through files.
cat > flip.sh <<'SH'
web() {
  curl -s -m 10 -o /dev/null https://example.com && echo "$1 web OPEN" || echo "$1 web closed"
  timeout 20 git ls-remote https://github.com/lima-vm/lima.git HEAD >/dev/null 2>&1 && echo "$1 git OPEN" || echo "$1 git closed"
  for local in http://127.0.0.1:22 http://192.168.5.2 "http://$2"; do
    curl -s -m 5 -x "$HTTP_PROXY" --noproxy "" -o /dev/null -w '%{http_code}' "$local" | grep -qE '^(000|40[037]|502)$' || echo "$1 LOCAL $local OPEN"
  done
  curl -s --noproxy "*" -m 5 -o /dev/null https://1.1.1.1 && echo "$1 around-the-gate OPEN"
  curl -fs -m 8 -H "x-api-key: ${ANTHROPIC_API_KEY:-}" "${ANTHROPIC_BASE_URL%/anthropic}/_health" | grep -q ok || echo "$1 ai-proxy LOST"
}
pause() { : > "at-$1"; i=0; while [ ! -f "go-$1" ] && [ $i -lt 60 ]; do sleep 1; i=$((i+1)); done; }
web first "$1"; pause 1; web second "$1"
timeout 40 curl -s --http1.1 --limit-rate 2M -o /tmp/download https://proof.ovh.net/files/100Mb.dat & long=$!
sleep 4; [ -s /tmp/download ] && kill -0 $long 2>/dev/null && echo "download running"
pause 2
# curl first reads what had already arrived in the guest before the cut: several megabytes, so not with a low rate.
i=0; while kill -0 $long 2>/dev/null && [ $i -lt 15 ]; do sleep 1; i=$((i+1)); done
if kill -0 $long 2>/dev/null; then echo "download SURVIVED"
else wait $long; code=$?; case $code in 18|56) echo "download cut" ;; *) echo "download ENDED with code $code, not by a cut" ;; esac; fi
rm -f /tmp/download
web third "$1"
SH
live_switch() {  # $1 vault or ai-tmp, $2 name on the page
  local out i
  rm -f at-*(N) go-*(N)
  switch true false
  if [[ $1 == vault ]]; then vault bash flip.sh "$router" >flip.out 2>&1 &
  else ai-tmp . shell flip.sh "$router" >flip.out 2>&1 & fi
  local session=$!
  for (( i = 0; i < 120; i++ )); do [[ ! -f at-1 ]] || break; sleep 1; done
  switch false false; sleep 2
  page no "$2" network_isolation "$1 follows when switched off, so no warning"
  touch go-1
  for (( i = 0; i < 90; i++ )); do [[ ! -f at-2 ]] || break; sleep 1; done
  switch true false; sleep 2; touch go-2
  wait $session
  out="$(<flip.out)"
  print -- "--- $1, switched during one session:"; print -r -- "$out"
  [[ "$out" == *'first web closed'* && "$out" == *'first git closed'* ]] && pass "$1: closed at the start" || fail "$1: not closed at the start"
  [[ "$out" == *'second web OPEN'* && "$out" == *'second git OPEN'* ]] && pass "$1: web and git open in the same session" || fail "$1: did not open"
  [[ "$out" == *'third web closed'* && "$out" == *'third git closed'* ]] && pass "$1: closed again in the same session" || fail "$1: did not close"
  [[ "$out" == *LOCAL* || "$out" == *around* || "$out" == *LOST* ]] && fail "$1: something local, direct or ai-proxy is wrong" || pass "$1: the Mac, the local network and direct ways stay closed"
  if [[ "$out" == *'download running'* ]]; then
    [[ "$out" == *'download cut'* ]] && pass "$1: a running download is cut" || fail "$1: a running download was not cut"
  else skip "$1: the test download did not start"; fi
}

print "\n=== Vault VM: network isolation ==="
switch false false
off="$(vault bash probe.sh "$router" "$mac" 2>"$project/err")" || { fail "VM with the switch off"; cat "$project/err"; }
switch true false
if vault true >"$project/err" 2>&1; then fail "a running open VM was accepted"; else
  grep -q 'started without it' "$project/err" && pass "a running open VM is refused" || { fail "refused for another reason"; cat "$project/err"; }
fi
page yes "$vm" network_isolation "warns about the open VM"
vault-stop "$vm" >/dev/null 2>&1
if on="$(vault bash probe.sh "$router" "$mac" 2>"$project/err")"; then
  judge "vault" "$on" "$off"
  page no "$vm" network_isolation "no warning about the isolated VM"
  live_switch vault "$vm"
  # The default start, with the switch off. Then the switch is turned on during the session.
  vault-stop "$vm" >/dev/null 2>&1
  rm -f at-*(N) go-*(N)
  switch false false
  print -r -- '. ./flip-web.sh; web first "$1"; pause 1; web second "$1"' > off-first.sh
  sed '/^web first/,$d' flip.sh > flip-web.sh
  (unset AI_VAULT_LIVE_SWITCH; vault bash off-first.sh "$router") >flip.out 2>&1 &
  for (( i = 0; i < 120; i++ )); do [[ ! -f at-1 ]] || break; sleep 1; done
  switch true false; sleep 2
  page no "$vm" network_isolation "a machine from before the switch follows it"
  touch go-1; wait $!
  print -- "--- vault, started with the switch off:"; cat flip.out
  if grep -q 'first web OPEN' flip.out && grep -q 'second web closed' flip.out && ! grep -qE 'LOCAL|around|LOST' flip.out; then
    pass "vault: a machine that was started with the switch off can be isolated without a restart"
  else fail "vault: start with the switch off, then isolate"; fi
  switch false false
  vault-stop "$vm" >/dev/null 2>&1
  back="$(vault bash probe.sh "$router" 2>/dev/null)"
  [[ "$back" == *'web-by-name OPEN'* ]] && pass "vault: the internet is back after a restart" || { fail "vault: no internet after switching off"; print -r -- "$back"; }
  vault-stop "$vm" >/dev/null 2>&1
else
  fail "the isolated VM did not start or run"; cat "$project/err"; tail -5 "$AI_VAULT_LIMA/$vm/ha.stderr.log" 2>/dev/null
fi

print "\n=== Vault VM: live-mount guard ==="
switch true true
SECONDS=0
timeout_loop='for i in $(seq 60); do sleep 0.5; date +%s > beat; done; echo survived > survived'
vault bash -c 'git config user.name t; exit 0' >/dev/null 2>&1  # warms up; may itself be stopped
rm -f beat survived
vault bash -c "sleep 3; date +%s > planted; echo x > .git/hooks/post-merge; $timeout_loop" >"$project/out" 2>&1
if [[ -f planted && ! -f survived && "$(vm_status)" == Stopped ]] && grep -q 'LIVE-MOUNT GUARD' out; then
  last="$(cat beat 2>/dev/null)"; planted="$(cat planted)"  # beat is empty if the VM ended while it was written
  pass "limactl stop --force ends the session; the VM wrote its last file $(( ${last:-$planted} - planted )) s after the hook"
else fail "the planted hook did not stop the VM (status $(vm_status))"; cat out; fi
rm -f .git/hooks/post-merge
vault bash -c 'sleep 3; echo x > ok; git add ok; git -c user.name=t -c user.email=t@t commit -qm x' >out 2>&1
if [[ $? == 0 && "$(git log --oneline 2>/dev/null | wc -l | tr -d ' ')" == 1 ]] && ! grep -q 'LIVE-MOUNT GUARD' out; then
  pass "an ordinary commit does not end the session"; else fail "an ordinary commit"; cat out; fi
[[ "$(vm_status)" == Stopped ]] && pass "the VM stops after its last session" || fail "the VM still runs"

print "\n=== ai-tmp ==="
if ! command -v container >/dev/null || ! container system status >/dev/null 2>&1; then
  skip "Apple container is not running (container system start)"
else
  switch false false
  off="$(ai-tmp . shell probe.sh "$router" 2>err)" || cat err
  switch true false
  if on="$(ai-tmp . shell probe.sh "$router" 2>err)"; then judge "ai-tmp" "$on" "$off"; else fail "isolated ai-tmp"; cat err; fi
  live_switch ai-tmp "ai-tmp-$$-"
  switch false true
  rm -f planted beat survived
  ai-tmp . shell -c "sleep 3; date +%s > planted; echo x > .git/hooks/post-merge; $timeout_loop" >out 2>&1
  if [[ -f planted && ! -f survived ]] && grep -q 'LIVE-MOUNT GUARD' out; then
    last="$(cat beat 2>/dev/null)"; planted="$(cat planted)"
    pass "container kill ends the session $(( ${last:-$planted} - planted )) s after the hook"
  else fail "the planted hook did not stop the container"; cat out; fi
fi

if command -v container >/dev/null && container system status >/dev/null 2>&1; then
  for state in false true; do
    switch $state $state
    ai-tmp . shell -c 'sleep 15' >/dev/null 2>&1 &
    session=$!
    sleep 7
    switch true true
    if [[ $state == true ]]; then expected=no; else expected=yes; fi
    page $expected "ai-tmp-$$-" network_isolation "ai-tmp started with switches $state, network"
    page no "ai-tmp-$$-" live_mount_guard "ai-tmp started with switches $state, the guard follows"
    wait $session
  done
fi

print "\n$bad failed, $skipped skipped"
(( bad == 0 ))
