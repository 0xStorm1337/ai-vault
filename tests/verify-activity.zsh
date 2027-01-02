#!/bin/zsh
export AI_VAULT_LIVE_SWITCH=off
# vault, ai-tmp and vault-pull write the activity log, with the real ai-proxy and a fake guest.
set -eu
source "${0:A:h:h}/shell/ai-sandbox.zsh"
tmp=$(mktemp -d /tmp/ai-activity.XXXXXX)
tmp=${tmp:A}
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/project" "$tmp/bin" "$tmp/run" "$tmp/vault"
cd "$tmp/project"
export AI_VAULT_SETTINGS="$tmp/settings.json"
export AI_VAULT_VOL="$tmp/vault" AI_VAULT_LIMA="$tmp/vault/lima" AI_VAULT_MODE=project AI_VAULT_SERVICES="$tmp/none.json"
export USER= TMPDIR="$tmp/run" T="$tmp" ANTHROPIC_API_KEY=REAL-key-of-the-test
AI_VAULT_RSYNC=$("$AI_VAULT_HOME/bin/ai-sandbox" rsync-path)
export AI_VAULT_RSYNC
_iterm_set_profile() { :; }
cat > "$tmp/bin/limactl" <<'SH'
#!/bin/sh
case "$*" in
 --version) echo "limactl version 2.3.1";;
 'list -q') echo vault-base; echo linux-test;;
 'list -f '*) echo Running;;
 'list --json '*) echo "{\"config\":{\"os\":\"Linux\",\"vmType\":\"vz\",\"networkOpts\":{\"hostLoopback\":false},\"mounts\":[{\"location\":\"$T/project\"}]}}";;
 shell*) shift 4; exec "$@";;
esac
SH
cat > "$tmp/bin/agent" <<'SH'
#!/bin/sh
[ -z "$ANTHROPIC_BASE_URL" ] || curl -s -o /dev/null -w "%{http_code}" -X POST -H "x-api-key: $ANTHROPIC_API_KEY" "$ANTHROPIC_BASE_URL/v1/files" > "$T/refused"
echo changed > "$T/project/made-by-agent"
mkdir -p "$T/project/.git/hooks"
echo x > "$T/project/.git/hooks/post-checkout"
exit "${2:-0}"
SH
printf '#!/bin/sh\nexec sleep 30\n' > "$tmp/bin/ssh"
chmod +x "$tmp"/bin/*
export PATH="$tmp/bin:$PATH"
logs() { print -l "$AI_VAULT_VOL"/activity/*.jsonl(Nom); }
latest() { local -a all=("${(@f)$(logs)}"); print -r -- "$all[1]"; }
fail() { print -u2 "FAIL: $1"; cat "$(latest)" >&2; exit 1; }
expect() { jq -se "$1" "$(latest)" >/dev/null || fail "$1"; }

rc=0
vault --name linux-test agent --exit 7 >/dev/null 2>"$tmp/err" || rc=$?
[[ $rc == 7 ]] || fail "exit status $rc"
expect '.[0] | .k=="start" and .where=="vault" and .vm=="linux-test" and .mode=="live" and .proxy and .cmd=="agent --exit 7"'
expect 'map(select(.k=="proxy"))[0].providers == ["anthropic"]'
expect 'map(select(.k=="blocked"))[0].path == "/anthropic/v1/files"'
expect 'map(select(.k=="file")) == (map(select(.k=="file" and .path=="made-by-agent" and .change=="added")) | .[0:1])'
expect 'map(select(.k=="git"))[0].total > 0'
expect '.[-1] | .k=="end" and .status==7'
if grep -q REAL "$(latest)"; then fail 'the key is in the log'; fi
[[ "$(ls "$AI_VAULT_VOL/activity" | wc -l)" -eq 1 ]] || fail 'the file list was not removed'

vault --name linux-test --no-proxy true >/dev/null 2>&1
expect '(.[0].proxy | not) and (map(select(.k=="proxy" or .k=="file")) == []) and .[-1].status==0'

before=$(logs | wc -l)
AI_VAULT_ACTIVITY=off vault --name linux-test --no-proxy true >/dev/null 2>&1
[[ $(logs | wc -l) == $before ]] || fail 'recorded although it is off'

# Turned off as a setting: no log, but the proxy still refuses requests and the Git warning still comes.
vault-logs off >/dev/null
rm -rf "$tmp/project/.git"
rc=0
vault --name linux-test agent --exit 7 >/dev/null 2>"$tmp/err" || rc=$?
[[ $rc == 7 && $(logs | wc -l) == $before ]] || fail 'recorded although the setting is off'
grep -q 'WARNING: .git/config or .git/hooks changed' "$tmp/err" || fail 'no Git warning without the log'
[[ "$(<"$tmp/refused")" == 403 ]] || fail 'the proxy rules changed without the log'
vault-logs on >/dev/null

# A log that cannot be written does not stop the session.
chmod 500 "$AI_VAULT_VOL/activity"
vault --name linux-test --no-proxy true >/dev/null 2>"$tmp/err"
grep -q 'not recorded' "$tmp/err" || fail 'missing notice'
chmod 700 "$AI_VAULT_VOL/activity"

container() {
  while [[ "$1" != -v ]]; do shift; done
  print new > "${2%:/workspace}/from-copy"
  return 5
}
rc=0
ai-tmp --no-proxy --copy >/dev/null 2>&1 || rc=$?
[[ $rc == 5 ]] || fail "ai-tmp exit status $rc"
expect '.[0].where=="tmp" and .[0].mode=="copy" and .[0].cmd=="opencode"'
expect 'map(select(.k=="file") | [.change,.path]) == [["added","from-copy"]]'
expect '.[-1].status==5'

AI_VAULT_VOL="$tmp/locked" ai-tmp --no-proxy --copy >/dev/null 2>"$tmp/err" || true
grep -q 'vault is locked' "$tmp/err" && [[ ! -e "$tmp/locked" ]] || fail 'locked vault'
print 'PASS: vault and ai-tmp record sessions, keep their exit status and never depend on the log'
