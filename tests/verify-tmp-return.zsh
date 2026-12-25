#!/bin/zsh
# Run the real transfer in both modes with a synthetic container workspace.
set -eu
root="${0:A:h:h}"
source "$root/shell/ai-sandbox.zsh"
AI_VAULT_RSYNC=$("$root/bin/ai-sandbox" rsync-path)
export AI_VAULT_RSYNC
tmp=$(mktemp -d /tmp/ai-return.XXXXXX)
trap 'rm -rf "$tmp"' EXIT
export TMPDIR="$tmp"
_iterm_set_profile() { :; }
container() {
  while [[ "$1" != -v ]]; do shift; done
  local stage="${2%:/workspace}"
  [[ "$stage" == "$tmp"/ai-tmp-copy.* ]] || return 1
  mkdir "$stage/sub"
  print updated > "$stage/file"
  print ignored > "$stage/sub/.Git"
  mkfifo "$stage/pipe"
  python3 -c 'import socket,sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$stage/sock"
}
for mode in auto manual; do
  mkdir "$tmp/$mode project"
  cd "$tmp/$mode project"
  print original > file
  if [[ "$mode" == auto ]]; then
    ai-tmp --no-proxy --copy --apply
  else
    out=$(ai-tmp --no-proxy --copy)
    line=${out##*To apply non-.git changes: }
    # Parse only the generated arguments. Never evaluate diff output as shell code.
    args=( "${(@Q)${(z)line}}" )
    [[ "${args[1]}" == "$AI_VAULT_RSYNC" ]]
    [[ "${args[(Ie)--no-devices]}" != 0 && "${args[(Ie)--no-specials]}" != 0 ]]
    "$AI_VAULT_RSYNC" "${args[@]:1}"
  fi
  [[ "$(cat file)" == updated && ! -e sub/.Git && ! -e pipe && ! -e sock ]] ||
    { print -u2 "FAIL: $mode return"; exit 1; }
  print "PASS: $mode return updates regular files and skips Git entries, FIFO and socket"
done

# A failing receiver can already have written some files. Keep the entire source.
export REAL_RSYNC="$AI_VAULT_RSYNC"
cat > "$tmp/fail-apply" <<'SH'
#!/bin/sh
if [ "$1" = -ac ]; then exit 23; fi
exec "$REAL_RSYNC" "$@"
SH
chmod +x "$tmp/fail-apply"
mkdir "$tmp/error"
cd "$tmp/error"
print original > file
rc=0
AI_VAULT_RSYNC="$tmp/fail-apply" ai-tmp --no-proxy --copy --apply > "$tmp/result" 2>&1 || rc=$?
kept=$(sed -n 's/^Apply failed. The edited copy is kept at: //p' "$tmp/result")
[[ $rc != 0 && -n "$kept" && -f "$kept/file" && "$(cat "$kept/file")" == updated ]] ||
  { print -u2 "FAIL: missing failure status or lost edits (rc=$rc)"; exit 1; }
! grep -q '^Applied ' "$tmp/result" || exit 1
print 'PASS: receiver failure returns an error and preserves the edited copy'

# Excluded files never reach the guest, and guest file names cannot send commands to the terminal.
container() {
  while [[ "$1" != -v ]]; do shift; done
  local stage="${2%:/workspace}"
  [[ -f "$stage/file" ]] || return 1
  (cd "$stage" && find . -mindepth 1 | sort) > "$tmp/visible"
  [[ -z "${GUEST_FILE:-}" ]] || print guest > "$stage/$GUEST_FILE"
}
mkdir -p "$tmp/secrets/.git/hooks" "$tmp/secrets/.git/modules/a/hooks" "$tmp/secrets/.docker" "$tmp/secrets/.kube"
cd "$tmp/secrets"
for secret in .env .envrc id_rsa id_ecdsa .pgpass prod.tfstate private.txt .docker/config.json .kube/config \
  .git/config .git/config.worktree .git/hooks/pre-push .git/modules/a/config .git/modules/a/hooks/x; do
  print secret > "$secret"
done
print private.txt > .vaultignore
print original > file
ai-tmp --no-proxy --copy > "$tmp/result"
[[ ! -s "$tmp/result" ]] || { print -u2 'FAIL: excluded host files are reported as changes'; cat "$tmp/result" >&2; exit 1; }
if (cd "$tmp/secrets" && grep -rl secret .) | grep -Fxf "$tmp/visible"; then print -u2 'FAIL: the guest received a secret'; exit 1; fi
GUEST_FILE=$'a\033]0;hijack\007b' ai-tmp --no-proxy --copy > "$tmp/result" 2>&1
grep -q hijack "$tmp/result" && ! grep -q $'\033' "$tmp/result" || { print -u2 'FAIL: raw terminal codes in the diff'; exit 1; }
# Work in an excluded place is not applied, but it is not lost either.
GUEST_FILE=.env ai-tmp --no-proxy --copy --apply > "$tmp/result"
kept=$(sed -n 's/^Staged copy kept at: //p' "$tmp/result")
[[ "$(cat .env)" == secret && "$(cat "$kept/.env")" == guest ]] || { print -u2 'FAIL: excluded guest file applied or lost'; exit 1; }
print 'PASS: secrets stay on the host, file names are escaped, excluded guest files are kept but not applied'

container() { touch "$tmp/launched"; return 17; }
cat > "$tmp/unsupported" <<'SH'
#!/bin/sh
if [ "$1" = --version ]; then echo 'openrsync: protocol version 29'; exit 0; fi
exec "$REAL_RSYNC" "$@"
SH
chmod +x "$tmp/unsupported"
unset AI_VAULT_RSYNC
AI_VAULT_RSYNC="$tmp/unsupported"
rc=0
ai-tmp --no-proxy --copy > "$tmp/result" 2>&1 || rc=$?
[[ $rc != 0 && ! -e "$tmp/launched" ]] || { print -u2 'FAIL: unsupported rsync launched a container'; exit 1; }
print 'PASS: unsupported unexported rsync override refused before container startup'
AI_VAULT_RSYNC="$REAL_RSYNC"
rc=0
ai-tmp --no-proxy --copy || rc=$?
[[ $rc == 17 && -e "$tmp/launched" ]]
print 'PASS: container exit status preserved'
