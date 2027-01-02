#!/bin/zsh
export AI_VAULT_LIVE_SWITCH=off AI_VAULT_SETTINGS=/nonexistent/settings.json  # not the settings of this Mac
# vault/oc --github and --service with the real ai-proxy, a fake Lima and a fake SSH tunnel.
set -eu
source "${0:A:h:h}/shell/ai-sandbox.zsh"
tmp=$(mktemp -d)
tmp=${tmp:A}
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/project" "$tmp/bin" "$tmp/run" "$tmp/volume/lima"
cd "$tmp/project"
export AI_VAULT_VOL="$tmp/volume" AI_VAULT_LIMA="$tmp/volume/lima" AI_VAULT_MODE=project AI_VAULT_SERVICES="$tmp/services.json"
export USER= TMPDIR="$tmp/run" T="$tmp"  # An empty USER keeps the real Keychain out.
export AI_VAULT_SERVICE_GITHUB=REAL ANTHROPIC_API_KEY=REAL AI_VAULT_SERVICE_MY_API=REAL
print '{"my-api":{"url":"https://api.example.com","allow":["GET /a"]}}' > "$AI_VAULT_SERVICES"
_iterm_set_profile() { :; }
_ai_vault_copy_workspace() { :; }
cat > "$tmp/bin/limactl" <<'SH'
#!/bin/sh
echo "$*" >> "$T/calls"
case "$*" in
 --version) echo "limactl version 2.3.1";;
 'list -q') echo vault-base; echo linux-test;;
 'list -f '*) echo Running;;
 'list --json '*) echo '{"config":{"os":"Linux","vmType":"vz","networkOpts":{"hostLoopback":false},"mounts":[]}}';;
 shell*) printf '%s\n' "$@" > "$T/session";;
esac
SH
cat > "$tmp/bin/ssh" <<'SH'
#!/bin/sh
[ ! -e "$T/no-tunnel" ] || exit 1
[ ! -e "$T/late-tunnel" ] || { rm "$T/late-tunnel"; exit 255; }
exec sleep 30
SH
cat > "$tmp/bin/security" <<'SH'
#!/bin/bash
echo "$*" >> "$T/keychain"
case "$1" in
 -i) read -r line; echo "$line" >> "$T/keychain-stdin"; hex=${line##* }
     printf "$(printf '%s' "$hex" | sed 's/../\\x&/g')" > "$T/stored";;
 find-generic-password) case "$*" in *-w) [ ! -e "$T/bad-keychain" ] && cat "$T/stored";; esac;;
esac
SH
chmod +x "$tmp"/bin/*
export PATH="$tmp/bin:$PATH"
has() { grep -q -- "$1" "$tmp/session" || { print -u2 "Missing $1"; cat "$tmp/session" >&2; exit 1; }; }
lacks() { if grep -q -- "$1" "$tmp/session"; then print -u2 "Unexpected $1"; exit 1; fi; }
refused() {
  local expected=$1
  shift
  rm -f "$tmp/session" "$tmp/calls"
  if "$@" >/dev/null 2>"$tmp/err"; then print -u2 "Unexpected success: $*"; exit 1; fi
  if [[ -e "$tmp/session" ]] || ! grep -q -- "$expected" "$tmp/err"; then
    print -u2 "Expected '$expected' from $*"; cat "$tmp/err" >&2; exit 1
  fi
}
run=(--copy --name linux-test)

vault $run true >/dev/null
has ANTHROPIC_API_KEY=ai_cap_
lacks AI_VAULT_

vault $run --github octo/demo --service my-api true >/dev/null
has '^AI_VAULT_GITHUB_URL=http://127.0.0.1:[0-9]*/github$'
has '^AI_VAULT_MY_API_URL=http://127.0.0.1:[0-9]*/my-api$'
has '^AI_VAULT_TOKEN=ai_cap_'
has ANTHROPIC_API_KEY=ai_cap_
lacks REAL

oc $run --no-proxy --service my-api >/dev/null
has '^AI_VAULT_TOKEN=ai_cap_'
has '^opencode$'
lacks ANTHROPIC
lacks REAL

# OpenCode gets the proxy addresses as configuration, and no background server that keeps an old token.
export OLLAMA_API_KEY=REAL
oc $run run hi --model x >/dev/null
[[ "$(tail -6 "$tmp/session" | tr '\n' ' ')" == 'opencode run --standalone hi --model x ' ]] || { cat "$tmp/session"; exit 1; }
sed -n 's/^OPENCODE_CONFIG_CONTENT=//p' "$tmp/session" | jq -e '.provider |
  (.anthropic.options.baseURL | test("^http://127.0.0.1:[0-9]+/anthropic/v1$")) and
  (."ollama-cloud".options.baseURL | test("^http://127.0.0.1:[0-9]+/ollama/v1$"))' >/dev/null
has '^OLLAMA_API_KEY=ai_cap_'
lacks REAL
oc $run >/dev/null
[[ "$(tail -2 "$tmp/session" | tr '\n' ' ')" == 'opencode --standalone ' ]]
oc $run session list >/dev/null
lacks '^--standalone$'
unset OLLAMA_API_KEY

# A password manager is asked once, can use the terminal, and its key stays out of the guest and out of arguments.
cat > "$tmp/bin/manager" <<'SH'
#!/bin/sh
echo asked >> "$T/asked"
read -r password
[ "$password" = unlock ] && echo REAL-from-manager
SH
chmod +x "$tmp/bin/manager"
cp "$AI_VAULT_SERVICES" "$tmp/services.saved"
print '{"my-api":{"url":"https://api.example.com","allow":["GET /a"],"key_command":["manager","get"]}}' > "$AI_VAULT_SERVICES"
print unlock | vault $run --service my-api true >/dev/null
has '^AI_VAULT_MY_API_URL='
lacks REAL
[[ "$(<"$tmp/asked")" == asked ]]
if grep -q REAL "$tmp/calls"; then print -u2 'The key was passed as an argument'; exit 1; fi
print unlock | (set -x; vault $run --service my-api true; print still-on) >/dev/null 2>"$tmp/trace"
if grep -q REAL-from-manager "$tmp/trace"; then print -u2 'set -x printed the key'; exit 1; fi
grep -q 'print still-on' "$tmp/trace"  # Tracing comes back after vault.
print wrong | refused "key_command for 'my-api' failed" vault $run --service my-api true
[[ ! -e "$tmp/calls" ]]
USER=tester ai-keys list | grep -q '^my-api .*key_command'
if print token | USER=tester ai-keys set my-api >/dev/null 2>&1; then print -u2 'Saved a key that is never used'; exit 1; fi
cp "$tmp/services.saved" "$AI_VAULT_SERVICES"
rm -f "$tmp/calls"

# Wrong settings stop before the VM is touched.
for flag in --github --service; do
  refused "requires a value" vault $run $flag
  refused "requires a value" oc $run $flag
done
refused "owner/repo" vault $run --github demo true
refused "not in" vault $run --service other true
AI_VAULT_SERVICE_GITHUB= refused "ai-keys set github" vault $run --github octo/demo true
cp "$AI_VAULT_SERVICES" services.json
# The guest must not reach the rules in any session, with or without --service.
AI_VAULT_SERVICES="$PWD/services.json" refused "outside the project" vault $run true
ln -s "$PWD/services.json" "$tmp/link.json"
AI_VAULT_SERVICES="$tmp/link.json" refused "outside the project" vault $run --service my-api true
ln "$AI_VAULT_SERVICES" hard-link.json
refused "no hard links" vault $run true
refused "no hard links" vault $run --service my-api true
refused "no hard links" ai-tmp . true
rm hard-link.json
AI_VAULT_SERVICES="$PWD/sub/not-created-yet.json" refused "outside the project" vault $run true
ln -s "$PWD" "$tmp/alias"
AI_VAULT_SERVICES="$PWD/services.json" refused "outside the project" _ai_vault_check_safe_dir "$tmp/alias" test
[[ ! -e "$tmp/calls" ]]
# A guest that has just booted may refuse the first tunnel.
touch "$tmp/late-tunnel"
vault $run --github octo/demo true >/dev/null
has '^AI_VAULT_TOKEN=ai_cap_'
[[ ! -e "$tmp/late-tunnel" ]]
touch "$tmp/no-tunnel"
refused "SSH tunnel" vault $run --github octo/demo true
[[ -z "$(print -l "$TMPDIR"/*(N))" ]]
sleep 1
if pgrep -f "$TMPDIR/ai-proxy" >/dev/null; then print -u2 'A proxy outlived its session'; exit 1; fi

long="github_pat_$(printf 'aB3_%.0s' {1..80})"
print -r -- " $long " | USER=tester ai-keys set my-api > "$tmp/out"
[[ "$(<"$tmp/stored")" == "$long" ]] && grep -q "(${#long} characters)" "$tmp/out"
if grep -q "$long" "$tmp/out" "$tmp/keychain"; then print -u2 'The key was printed or passed as an argument'; exit 1; fi
grep -q '^add-generic-password -U -a "tester" -s "ai-sandbox:AI_VAULT_SERVICE_MY_API" -X ' "$tmp/keychain-stdin"
bad_key() { if print -r -- "$1" | USER=tester ai-keys set my-api >/dev/null 2>&1; then print -u2 "Bad key saved"; exit 1; fi; }
bad_key ""
bad_key $'\e[200~token\e[201~'
bad_key "$(printf 'x%.0s' {1..1001})"
touch "$tmp/bad-keychain"
bad_key token
rm "$tmp/bad-keychain"
USER=tester ai-keys rm github >/dev/null
grep -q 'delete-generic-password .*ai-sandbox:AI_VAULT_SERVICE_GITHUB' "$tmp/keychain"
USER=tester ai-keys list | grep -q '^my-api '
reject_typo() { if USER=tester ai-keys set anthropc >/dev/null 2>&1; then exit 1; fi; }
reject_typo
# Invalid keys in services.json (globs, spaces, uppercase) are ignored by ai-keys list/set.
print '{"my-api":{"url":"https://api.example.com","allow":["GET /a"]},"* bad":{"url":"https://api.example.com","allow":["GET /a"]}}' > "$AI_VAULT_SERVICES"
USER=tester ai-keys list > "$tmp/list-out"
grep -q '^my-api ' "$tmp/list-out" && ! grep -q 'bad' "$tmp/list-out" || { print -u2 'Invalid service key leaked into ai-keys list'; exit 1; }
if print -r -- "token" | USER='bad"user' ai-keys set my-api >/dev/null 2>&1; then
  print -u2 'Invalid USER accepted by ai-keys set'; exit 1
fi
# Without an account name, Keychain would match the items of every account and ai-proxy would not find the key.
: > "$tmp/keychain"
: > "$tmp/keychain-stdin"
for no_user in USER= "-u USER"; do
  for action in set rm; do
    if print token | env ${=no_user} "$AI_VAULT_HOME/bin/ai-sandbox" keys $action my-api >/dev/null 2>"$tmp/err"; then
      print -u2 "ai-keys $action worked without USER"; exit 1
    fi
    grep -q '^Nothing ' "$tmp/err" || { cat "$tmp/err" >&2; exit 1; }
  done
  env ${=no_user} "$AI_VAULT_HOME/bin/ai-sandbox" keys list > "$tmp/list-out"
  grep -q '^my-api .*not set$' "$tmp/list-out"
done
[[ ! -s "$tmp/keychain" && ! -s "$tmp/keychain-stdin" ]] || { print -u2 'Keychain was used without USER'; exit 1; }
print 'PASS: --github and --service pass only a session token and fail before entering the VM'
