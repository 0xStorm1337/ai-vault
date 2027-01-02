#!/bin/zsh
export AI_VAULT_LIVE_SWITCH=off AI_VAULT_SETTINGS=/nonexistent/settings.json  # not the settings of this Mac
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
    # The printed command must check the copy again before it runs rsync.
    [[ "${args[1,4]}" == "python3 -I $root/bin/ai-vault-stage.py apply-copy" && "${args[5]}" == "$AI_VAULT_RSYNC" ]]
    [[ "${args[(Ie)--no-devices]}" != 0 && "${args[(Ie)--no-specials]}" != 0 ]]
    "${args[@]}"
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

# True if no entry of the current folder has exactly this spelling, also where the file system ignores case.
absent() { local -a names=(*(ND)); (( ! ${names[(Ie)$1]} )); }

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
# Work in an excluded place is not applied, but it is not lost either (including APFS case variants).
GUEST_FILE=.env ai-tmp --no-proxy --copy --apply > "$tmp/result"
kept=$(sed -n 's/^Staged copy kept at: //p' "$tmp/result")
[[ "$(cat .env)" == secret && "$(cat "$kept/.env")" == guest ]] || { print -u2 'FAIL: excluded guest file applied or lost'; exit 1; }
GUEST_FILE=.ENV ai-tmp --no-proxy --copy --apply > "$tmp/result"
[[ "$(cat .env)" == secret ]] && absent .ENV || { print -u2 'FAIL: uppercase .ENV was applied'; exit 1; }
GUEST_FILE=.VAULTIGNORE ai-tmp --no-proxy --copy --apply > "$tmp/result"
[[ "$(cat .vaultignore)" == private.txt ]] && absent .VAULTIGNORE || { print -u2 'FAIL: uppercase .VAULTIGNORE was applied'; exit 1; }
GUEST_FILE=PRIVATE.TXT ai-tmp --no-proxy --copy --apply > "$tmp/result"
kept=$(sed -n 's/^Staged copy kept at: //p' "$tmp/result")
[[ "$(cat private.txt)" == secret && "$(cat "$kept/PRIVATE.TXT")" == guest ]] && absent PRIVATE.TXT ||
  { print -u2 'FAIL: case variant of a .vaultignore entry was applied or lost'; exit 1; }
# No pattern catches these spellings, but APFS opens the excluded host file: U+017F is an s, U+212A a k.
print -l private.txt secrets.txt cafÉ.txt '/Build2/' > .vaultignore
print secret > secrets.txt; print secret > cafÉ.txt; mkdir Build2; print secret > Build2/out
for name in $'\u017fecrets.txt' $'caf\u00e9.txt' $'cafe\u0301.txt' $'node_module\u017f'; do
  mkdir -p node_modules
  rc=0
  GUEST_FILE="$name" ai-tmp --no-proxy --copy --apply > "$tmp/result" 2>&1 || rc=$?
  [[ $rc != 0 && "$(cat file)" == original ]] && absent "$name" && grep -q 'would replace the excluded host path' "$tmp/result" ||
    { print -u2 "FAIL: $name can replace an excluded host file"; exit 1; }
done
# Renaming a shared file to another case stays possible.
GUEST_FILE=FILE ai-tmp --no-proxy --copy --apply > "$tmp/result"
[[ "$(cat FILE)" == guest ]] || { print -u2 'FAIL: ordinary case change was refused'; exit 1; }

# Relative symlinks targeting .git and Unicode .git lookalikes are refused before --apply.
container() {
  while [[ "$1" != -v ]]; do shift; done
  local stage="${2%:/workspace}"
  print updated > "$stage/file"
  if [[ -n "${EVIL_LINK:-}" ]]; then
    ln -s "$EVIL_LINK" "$stage/link"
  elif [[ -n "${EVIL_NAME:-}" ]]; then
    print evil > "$stage/$EVIL_NAME"
  fi
}
mkdir -p "$tmp/hardened/.git/hooks"
cd "$tmp/hardened"
print original > file
rc=0
EVIL_LINK=".git/hooks/pre-commit" ai-tmp --no-proxy --copy --apply > "$tmp/result" 2>&1 || rc=$?
[[ $rc != 0 && "$(cat file)" == original && ! -L link ]] || { print -u2 'FAIL: relative .git symlink was applied'; exit 1; }
rc=0
EVIL_NAME=$'.\u200bgit' ai-tmp --no-proxy --copy --apply > "$tmp/result" 2>&1 || rc=$?
[[ $rc != 0 && "$(cat file)" == original ]] || { print -u2 'FAIL: Unicode Cf .git lookalike was applied'; exit 1; }
grep -qF "'.\\u200bgit'" "$tmp/result" || { print -u2 'FAIL: the refused name is not shown'; cat "$tmp/result" >&2; exit 1; }
print 'PASS: secrets stay on the host, file names are escaped, excluded/dangerous guest files are blocked'

# Refusals name guest paths without raw terminal codes, and no apply command is offered for such a copy.
container() {
  while [[ "$1" != -v ]]; do shift; done
  local stage="${2%:/workspace}"
  print updated > "$stage/file"
  ln -s .git/hooks "$stage/"$'x\033]0;hijack\007\u009b'
}
# Some rsync builds print bytes from 0x80 up as they are. This one always does.
cat > "$tmp/raw-rsync" <<'PY'
#!/usr/bin/env python3
import os, re, subprocess, sys
result = subprocess.run([os.environ['REAL_RSYNC'], *sys.argv[1:]], capture_output=True)
for stream, text in (sys.stdout, result.stdout), (sys.stderr, result.stderr):
    stream.buffer.write(re.sub(rb'\\#([23][0-7]{2})', lambda m: bytes([int(m[1], 8)]), text))
sys.exit(result.returncode)
PY
chmod +x "$tmp/raw-rsync"
for flags in --apply ''; do for engine in "$REAL_RSYNC" "$tmp/raw-rsync"; do
  rc=0
  AI_VAULT_RSYNC="$engine" ai-tmp --no-proxy --copy $=flags > "$tmp/result" 2>&1 || rc=$?
  [[ $rc != 0 && "$(cat file)" == original ]] && grep -q 'symlink target: .*hijack' "$tmp/result" &&
    ! grep -q 'To apply' "$tmp/result" || { print -u2 "FAIL: unsafe copy accepted (${flags:-manual})"; cat -v "$tmp/result" >&2; exit 1; }
  ! LC_ALL=C grep -q $'[\033\007\233]' "$tmp/result" || { print -u2 'FAIL: raw terminal codes in a refusal'; cat -v "$tmp/result" >&2; exit 1; }
done; done
# Ordinary names stay readable; tabs, line breaks and the columns before the name are kept.
[[ "$(print -rn -- $'>f+++++++++ caf\u00e9\tx\n*deleting   a\u009b\u202eb\n' | python3 -I "$root/bin/ai-vault-stage.py" escape)" == \
  $'>f+++++++++ caf\u00e9\tx\n*deleting   a\\#302\\#233\\#342\\#200\\#256b' ]] || { print -u2 'FAIL: wrong escaping'; exit 1; }
# Excluded entries are never applied, so what they contain does not block other work.
container() {
  while [[ "$1" != -v ]]; do shift; done
  local stage="${2%:/workspace}"
  print updated > "$stage/file"
  mkdir -p "$stage/node_modules/pkg"
  ln -s ../.git/hooks "$stage/node_modules/pkg/link"
}
ai-tmp --no-proxy --copy --apply > "$tmp/result"
[[ "$(cat file)" == updated && ! -e node_modules ]] || { print -u2 'FAIL: ignored content blocked the apply'; exit 1; }
# Nor does rsync name guest special files while it applies, and errors that name guest files are escaped.
container() {
  while [[ "$1" != -v ]]; do shift; done
  local stage="${2%:/workspace}"
  print updated > "$stage/file"
  mkfifo "$stage/"$'x\u009b31m\u202ey'
}
# Compare bytes: grep versions differ on raw ones.
raw_codes() { python3 -c 'import re, sys; sys.exit(not re.search(rb"\x9b|\xe2\x80\xae", open(sys.argv[1], "rb").read()))' "$1"; }
for engine in "$REAL_RSYNC" "$tmp/raw-rsync"; do
  print original > file
  AI_VAULT_RSYNC="$engine" ai-tmp --no-proxy --copy --apply > "$tmp/result" 2>&1
  [[ "$(cat file)" == updated ]] && ! raw_codes "$tmp/result" || { print -u2 'FAIL: --apply shows raw guest names'; cat -v "$tmp/result" >&2; exit 1; }
  print original > file
  out=$(AI_VAULT_RSYNC="$engine" ai-tmp --no-proxy --copy 2>&1)
  args=( "${(@Q)${(z)${out##*To apply non-.git changes: }}}" )
  "${args[@]}" > "$tmp/result" 2>&1
  print -r -- "$out" >> "$tmp/result"
  [[ "$(cat file)" == updated ]] && ! raw_codes "$tmp/result" || { print -u2 'FAIL: manual apply shows raw guest names'; cat -v "$tmp/result" >&2; exit 1; }
done
# An rsync error keeps its status. The folder cannot make way for the file while it holds an excluded file.
mkdir -p "$tmp/clash/"{stage,host/$'d\u009b\u202e'}
print guest > "$tmp/clash/stage/"$'d\u009b\u202e'
print secret > "$tmp/clash/host/"$'d\u009b\u202e/.env'
rc=0
python3 -I "$root/bin/ai-vault-stage.py" apply-copy "$tmp/raw-rsync" -ac --exclude=.env "$tmp/clash/stage/" "$tmp/clash/host/" > "$tmp/result" 2>&1 || rc=$?
[[ $rc == 23 ]] && grep -qF 'd\#302\#233\#342\#200\#256' "$tmp/result" && ! raw_codes "$tmp/result" ||
  { print -u2 "FAIL: rsync error lost or shown raw (rc=$rc)"; cat -v "$tmp/result" >&2; exit 1; }
print 'PASS: refusals are escaped, unsafe copies get no apply command, ignored content does not block'

# Host links that leave the project and special files are not copied. They are no deletions either.
mkdir -p "$tmp/links/sub" "$tmp/outside"
cd "$tmp/links"
print original > file
print outside > "$tmp/outside/data"
ln -s "$tmp/outside" logs
ln -s ../../outside sub/shared
ln -s "$tmp/outside" 'odd[1]*'
ln -s "$tmp/outside" $'line\nfeed'
ln -s "$tmp/outside" $'it\'s\u009b\u202e'
ln -s file inside
mkfifo pipe
container() { :; }
before=("$tmp"/ai-tmp-copy.*(N))
ai-tmp --no-proxy --copy > "$tmp/result" 2> "$tmp/notice"
after=("$tmp"/ai-tmp-copy.*(N))
[[ ! -s "$tmp/result" && ${#before} == ${#after} ]] || { print -u2 'FAIL: skipped host links reported as changes'; cat "$tmp/result" >&2; exit 1; }
grep -q 'left alone on return: 6 ' "$tmp/notice" && grep -q logs "$tmp/notice" || { print -u2 'FAIL: skipped paths not announced'; cat "$tmp/notice" >&2; exit 1; }
! raw_codes "$tmp/notice" || { print -u2 'FAIL: raw terminal codes in the skipped paths'; exit 1; }
container() {
  while [[ "$1" != -v ]]; do shift; done
  local stage="${2%:/workspace}"
  print updated > "$stage/file"
  mkdir -p "$stage/${GUEST_DIR:-logs}" "$stage/odd[1]*"
  print guest > "$stage/${GUEST_DIR:-logs}/new"
  print guest > "$stage/pipe"
  print guest > "$stage/sub/shared"
  print guest > "$stage/odd1x"
}
ai-tmp --no-proxy --copy --apply > "$tmp/result" 2> "$tmp/notice"
[[ "$(readlink logs)" == "$tmp/outside" && "$(readlink sub/shared)" == ../../outside && -L 'odd[1]*' && -p pipe ]] ||
  { print -u2 'FAIL: guest replaced a skipped host link or special file'; exit 1; }
[[ "$(cat file)" == updated && "$(cat odd1x)" == guest && ! -e "$tmp/outside/new" ]] || { print -u2 'FAIL: other changes not applied'; exit 1; }
kept=$(sed -n 's/^Staged copy kept at: //p' "$tmp/result")
[[ -f "$kept/logs/new" ]] || { print -u2 'FAIL: guest work at a skipped path was lost'; exit 1; }
# The printed command quotes such names for the shell without showing them raw.
print original > file
out=$(ai-tmp --no-proxy --copy 2>/dev/null)
print -r -- "$out" > "$tmp/result"
args=( "${(@Q)${(z)${out##*To apply non-.git changes: }}}" )
name=$'--filter=- /it\'s\u009b\u202e'
(( ${args[(Ie)$name]} )) && ! raw_codes "$tmp/result" || { print -u2 'FAIL: wrong quoting in the printed command'; exit 1; }
print original > file
rc=0
GUEST_DIR=LOGS ai-tmp --no-proxy --copy --apply > "$tmp/result" 2>&1 || rc=$?
[[ $rc != 0 && "$(cat file)" == original && -L logs ]] && absent LOGS || { print -u2 'FAIL: case variant of a skipped link was applied'; exit 1; }
print 'PASS: skipped host links and special files cause no diff and cannot be replaced'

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
