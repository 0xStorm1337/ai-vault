#!/bin/zsh
export AI_VAULT_LIVE_SWITCH=off AI_VAULT_SETTINGS=/nonexistent/settings.json  # not the settings of this Mac
set -eu
source "${0:A:h:h}/shell/ai-sandbox.zsh"
AI_VAULT_RSYNC=$("$AI_VAULT_HOME/bin/ai-sandbox" rsync-path)
tmp=$(mktemp -d)
tmp=${tmp:A}
trap 'rm -rf "$tmp"' EXIT
AI_VAULT_VOL="$tmp/volume"
AI_VAULT_LIMA="$tmp/lima"
state="$AI_VAULT_LIMA/test-vm"
mkdir -p "$AI_VAULT_VOL" "$state/.copy-baseline" "$tmp/host/.git" "$tmp/guest/.git" "$tmp/guest/sub"
touch "$state/ssh.config"
print reviewed > "$tmp/guest/file"
print private > "$tmp/guest/.git/config"
print 'gitdir: ../evil' > "$tmp/guest/sub/.git"
print guest-control > "$tmp/guest/.vaultignore"
ln -s /etc/passwd "$tmp/guest/escape"
mkfifo "$tmp/guest/dev.pipe"
python3 - "$tmp/guest" <<'PYSOCKET'
import os, socket, sys
os.chdir(sys.argv[1])
s = socket.socket(socket.AF_UNIX)
s.bind('dev.sock')
s.close()
PYSOCKET
print local-only > "$tmp/host/.vaultignore"
print original > "$tmp/host/file"
print removed-in-guest > "$tmp/host/obsolete"
print host-secret > "$tmp/host/.env"
print history > "$tmp/host/.git/config"
mkdir -p "$tmp/host/App.xcodeproj/project.xcworkspace"
print -r -- "$tmp/host" > "$state/.copy-source"
python3 "$AI_VAULT_HOME/bin/ai-vault-stage.py" rotate "$state"
local -a reply
_ai_vault_transfer_filters "$tmp/host"
command "$AI_VAULT_RSYNC" -rlp --prune-empty-dirs --exclude='.git' "${reply[@]}" "$tmp/host/" "$state/.copy-baseline/"
_ai_vault_rsync() {
  local -a args=("$@")
  local n
  for (( n=1; n<=${#args}; n++ )); do
    [[ "${args[n]}" != 'lima-test-vm:/workspace/' ]] || args[n]="$tmp/guest/"
  done
  if [[ -e "$tmp/fail-baseline" ]] && [[ "${args[1]}" == -rlpc && "${args[-1]}" == "$state/.copy-baseline/" ]]; then
    # Simulate a PARTIAL baseline write, not merely refusal before any write.
    cp "$tmp/stage2/files/file" "$state/.copy-baseline/file"
    command unlink "$tmp/fail-baseline"
    return 1
  fi
  command "$AI_VAULT_RSYNC" "${args[@]}"
}
mock_linux() { print '{"config":{"os":"Linux"}}'; }
limactl() { mock_linux; }
cd "$tmp/host"
# Crucial: the host changed BEFORE pull, long after initial copy.
print host-edited-after-copy > file
if vault-pull --name test-vm "$tmp/diverged"; then exit 1; fi
[[ -d "$tmp/diverged/files" && ! -e "$tmp/diverged/receipt.json" ]]
print original > file
# Missing during pull, restored before apply: no sealed receipt may exist.
command unlink obsolete
if vault-pull --name test-vm "$tmp/missing"; then exit 1; fi
print removed-in-guest > obsolete
[[ ! -e "$tmp/missing/receipt.json" ]]
if vault-pull --apply --delete "$tmp/missing"; then exit 1; fi
vault-pull --name test-vm "$tmp/stage"
print host-edited-after-copy > file
[[ ! -e "$tmp/stage/files/dev.pipe" && ! -e "$tmp/stage/files/dev.sock" ]]
[[ ! -e "$tmp/stage/files/.git" && ! -L "$tmp/stage/files/escape" ]]
[[ ! -e "$tmp/stage/files/sub/.git" && ! -e "$tmp/stage/files/.vaultignore" ]]
print 'gitdir: ../evil' > "$tmp/stage/files/sub/.git"
if python3 "$AI_VAULT_HOME/bin/ai-vault-stage.py" check "$tmp/stage" "$tmp/host"; then exit 1; fi
command unlink "$tmp/stage/files/sub/.git"
print metadata > "$tmp/stage/files/sub/.GIT"
if python3 "$AI_VAULT_HOME/bin/ai-vault-stage.py" check "$tmp/stage" "$tmp/host"; then exit 1; fi
command unlink "$tmp/stage/files/sub/.GIT"
if vault-pull --apply "$tmp/stage" 2> "$tmp/conflict"; then exit 1; fi
grep -q file "$tmp/conflict"
if vault-pull --apply --delete "$tmp/stage"; then exit 1; fi
[[ "$(cat file)" == host-edited-after-copy && -f obsolete ]]
print original > file
print later-guest-change > "$tmp/guest/file"
limactl() { print -u2 'Unexpected Lima call'; return 1; }
_ai_vault_ensure_unlocked() { return 1; }
# Noise outside the transfer set must not cause a false conflict.
mkdir -p App.xcodeproj/project.xcworkspace/xcuserdata/me
print xcode-generated > App.xcodeproj/project.xcworkspace/xcuserdata/me/state
print finder > .DS_Store
mkdir node_modules
print generated > node_modules/file
vault-pull --apply "$tmp/stage"
[[ "$(cat file)" == reviewed && -f obsolete && -f .env && -f .git/config ]]
[[ "$(cat .vaultignore)" == local-only ]]
# Baseline advanced, so a second pull/apply remains usable without host Git commits.
_ai_vault_ensure_unlocked() { return 0; }
limactl() { mock_linux; }
vault-pull --name test-vm "$tmp/stage2"
touch "$tmp/fail-baseline"
before_generation=$(cat "$state/.copy-generation")
if vault-pull --apply --delete "$tmp/stage2"; then exit 1; fi
[[ "$(cat file)" == later-guest-change && ! -e obsolete ]]
[[ "$(cat "$state/.copy-generation")" == "$before_generation" ]]
[[ "$(cat "$state/.copy-baseline/file")" == later-guest-change && -f "$state/.copy-baseline/obsolete" ]]
if vault-pull --apply "$tmp/stage2" > "$tmp/wrong-flags" 2>&1; then exit 1; fi
[[ "$(cat "$state/.copy-generation")" == "$before_generation" ]]
grep -q 'SAME flags' "$tmp/wrong-flags"
vault-pull --apply --delete "$tmp/stage2" > "$tmp/recovery"
grep -q 'recovering the baseline' "$tmp/recovery"
[[ "$(cat "$state/.copy-generation")" != "$before_generation" ]]
[[ "$(cat file)" == later-guest-change && ! -e obsolete && -f .env && -f .git/config ]]
if vault-pull --apply "$tmp/stage"; then exit 1; fi
if vault-pull --apply; then exit 1; fi
print modified-after-preview > "$tmp/stage2/files/file"
if vault-pull --apply "$tmp/stage2"; then exit 1; fi
# Malformed/obsolete and symlink receipts fail without tracebacks.
command unlink "$tmp/stage2/receipt.json"
ln -s "$tmp/missing-receipt" "$tmp/stage2/receipt.json"
if python3 "$AI_VAULT_HOME/bin/ai-vault-stage.py" check "$tmp/stage2" "$tmp/host" 2> "$tmp/error"; then exit 1; fi
grep -q 'Symlink receipt' "$tmp/error"
command unlink "$tmp/stage2/receipt.json"
printf '{}' > "$tmp/stage2/receipt.json"
if python3 "$AI_VAULT_HOME/bin/ai-vault-stage.py" check "$tmp/stage2" "$tmp/host" 2> "$tmp/error"; then exit 1; fi
! grep -q Traceback "$tmp/error"
vault-pull --name test-vm "$tmp/stage3"
# Equivalent content after refresh must still invalidate stages from the old generation.
python3 "$AI_VAULT_HOME/bin/ai-vault-stage.py" rotate "$state"
if vault-pull --apply "$tmp/stage3"; then exit 1; fi
ln -s .git/hooks "$tmp/guest/metadata-link"
if vault-pull --name test-vm "$tmp/stage4"; then exit 1; fi
command unlink "$tmp/guest/metadata-link"
ln -s .vaultignore "$tmp/guest/control-link"
if vault-pull --name test-vm "$tmp/stage4b"; then exit 1; fi
command unlink "$tmp/guest/control-link"
ln -s . "$tmp/guest/here"
ln -s here/.vaultignore "$tmp/guest/control-link"
if vault-pull --name test-vm "$tmp/stage4b2"; then exit 1; fi
command unlink "$tmp/guest/control-link"
command unlink "$tmp/guest/here"
# A refused guest name is shown without raw terminal codes.
ln -s .git/hooks "$tmp/guest/"$'x\033]0;hijack\007'
if vault-pull --name test-vm "$tmp/stage4c" 2> "$tmp/error"; then exit 1; fi
grep -q 'symlink target: .*hijack' "$tmp/error" && ! grep -q $'\033' "$tmp/error"
command unlink "$tmp/guest/"$'x\033]0;hijack\007'
# The Kelvin sign is a k on APFS: this name would replace the excluded .vault-token.
print host-secret > .vault-token
print guest > "$tmp/guest/"$'.vault-to\u212aen'
# The preview is safe to show, also with an rsync build that prints bytes from 0x80 up as they are.
export REAL_RSYNC="$AI_VAULT_RSYNC"
cat > "$tmp/raw-rsync" <<'PY'
#!/usr/bin/env python3
import os, re, subprocess, sys
result = subprocess.run([os.environ['REAL_RSYNC'], *sys.argv[1:]], capture_output=True)
for stream, text in (sys.stdout, result.stdout), (sys.stderr, result.stderr):
    stream.buffer.write(re.sub(rb'\\#([23][0-7]{2})', lambda m: bytes([int(m[1], 8)]), text))
sys.exit(result.returncode)
PY
chmod +x "$tmp/raw-rsync"
mkfifo "$tmp/guest/"$'x\u009b31m\u202ey'
# Compare bytes: grep versions differ on raw ones.
raw_codes() { python3 -c 'import re, sys; sys.exit(not re.search(rb"\x9b|\xe2\x80\xae", open(sys.argv[1], "rb").read()))' "$1"; }
vault-pull --name test-vm "$tmp/stage4c-fifo" > "$tmp/shown" 2>&1
! raw_codes "$tmp/shown" || { print -u2 'FAIL: raw guest names during a pull'; exit 1; }
# Errors go to standard error once, escaped, and the status is kept.
rc=0
AI_VAULT_RSYNC="$tmp/raw-rsync" _ai_vault_rsync_report -a "$tmp/missing"$'\u009b\u202e' "$tmp/nowhere/" > "$tmp/shown" 2> "$tmp/error" || rc=$?
[[ $rc == 23 && ! -s "$tmp/shown" && "$(grep -cF 'missing\#302\#233\#342\#200\#256' "$tmp/error")" == 1 ]] && ! raw_codes "$tmp/error" ||
  { print -u2 "FAIL: rsync error lost, repeated or shown raw (rc=$rc)"; cat -v "$tmp/shown" "$tmp/error" >&2; exit 1; }
print guest > "$tmp/guest/"$'c1\u009b31m'
AI_VAULT_RSYNC="$tmp/raw-rsync" vault-pull --name test-vm "$tmp/stage4d" > "$tmp/shown" 2>&1
for file in "$tmp/shown" "$tmp/stage4d/preview.txt"; do
  grep -qF 'c1\#302\#23331m' "$file" && ! raw_codes "$file" || { print -u2 'FAIL: raw terminal codes in the preview'; exit 1; }
done
command unlink "$tmp/guest/"$'c1\u009b31m'
command unlink "$tmp/guest/"$'x\u009b31m\u202ey'
if vault-pull --apply "$tmp/stage4d" 2> "$tmp/error"; then exit 1; fi
grep -q 'would replace the excluded host path' "$tmp/error"
[[ "$(cat .vault-token)" == host-secret ]]
names=(*(ND)); (( ! ${names[(Ie)$'.vault-to\u212aen']} ))
command unlink "$tmp/guest/"$'.vault-to\u212aen'
# Rules such as .ssh/ match folders only, so a guest file of that name is sent. It must not remove the host folder.
mkdir .ssh
print host-secret > .ssh/key
print guest > "$tmp/guest/.ssh"
vault-pull --name test-vm "$tmp/stage4e"
if vault-pull --apply --delete "$tmp/stage4e" 2> "$tmp/error"; then print -u2 'FAIL: guest file replaced an excluded folder'; exit 1; fi
grep -qF "'.ssh' would replace the excluded host path '.ssh'" "$tmp/error"
[[ -d .ssh && "$(cat .ssh/key)" == host-secret ]]
command unlink "$tmp/guest/.ssh"
# A host link that leaves the project is never sent, but a guest folder of that name is.
mkdir "$tmp/outside" "$tmp/guest/logs"
ln -s "$tmp/outside" logs
print guest > "$tmp/guest/logs/new"
vault-pull --name test-vm "$tmp/stage4f"
if vault-pull --apply "$tmp/stage4f" 2> "$tmp/error"; then print -u2 'FAIL: guest folder replaced a skipped host link'; exit 1; fi
grep -qF "'logs' would replace the excluded host path 'logs'" "$tmp/error"
[[ "$(readlink logs)" == "$tmp/outside" && ! -e "$tmp/outside/new" ]]
rm -r "$tmp/guest/logs"
command unlink logs
# Shared paths may still change between file and folder.
mkdir "$tmp/guest/was-folder"
print guest > "$tmp/guest/was-folder/inner"
print guest > "$tmp/guest/was-file"
vault-pull --name test-vm "$tmp/stage4g"
vault-pull --apply "$tmp/stage4g"
[[ -f was-folder/inner && -f was-file ]]
rm -r "$tmp/guest/was-folder" "$tmp/guest/was-file"
mkdir "$tmp/guest/was-file"
print guest > "$tmp/guest/was-file/inner"
print guest > "$tmp/guest/was-folder"
vault-pull --name test-vm "$tmp/stage4h"
vault-pull --apply --delete "$tmp/stage4h"
[[ -f was-file/inner && -f was-folder ]]
mv "$tmp/guest/file" "$tmp/guest/File"
vault-pull --name test-vm "$tmp/stage5"
vault-pull --apply --delete "$tmp/stage5"
python3 - <<'PYCASE'
from pathlib import Path
assert 'File' in [p.name for p in Path.cwd().iterdir()]
assert Path('File').read_text().strip() == 'later-guest-change'
PYCASE
print 'PASS: initial-copy conflicts blocked in both apply modes; noise ignored; second pull, deletions, controls and snapshot checks safe'
# The dashboard lists the files of each pull.
pulls=("$AI_VAULT_VOL"/activity/*.jsonl(N))
(( ${#pulls} )) && cat $pulls | jq -se 'any(.k=="start" and .where=="pull") and any(.k=="file") and any(.k=="end")' >/dev/null ||
  { print -u2 'FAIL: pulls are not in the activity log'; exit 1; }
