#!/bin/zsh
# The untrusted project must not run code on the host, hide Git changes or be a sensitive folder.
set -eu
root="${0:A:h:h}"
tmp=$(mktemp -d)
tmp=${tmp:A}
trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp/home" AI_VAULT_VOL="$tmp/volume" AI_VAULT_LIMA="$tmp/volume/lima" T="$tmp"
mkdir -p "$HOME/.ssh/keys" "$HOME/.aws" "$HOME/Library/Keychains" "$HOME/code/app" "$AI_VAULT_LIMA"
source "$root/shell/ai-sandbox.zsh"
fail() { print -u2 -- "FAIL: $1"; exit 1; }

# 1. Modules planted in the project are never imported by host-side Python.
mkdir "$tmp/planted"
for module in hashlib os re json pathlib shutil stat unicodedata tempfile secrets; do
  print 'open(__import__("posix").environ[b"T"] + b"/host-code-ran", "w").close()' > "$tmp/planted/$module.py"
done
print '*.log' > "$tmp/planted/.vaultignore"
mkdir -p "$tmp/planted/.git/hooks"
cd "$tmp/planted"
"$root/bin/ai-sandbox" vm-name "$PWD" >/dev/null
"$root/bin/ai-sandbox" git-fingerprint "$PWD" >/dev/null
_ai_vault_transfer_filters "$PWD"
[[ ! -e "$tmp/host-code-ran" ]] || fail 'a module from the project ran on the host'
if grep -nE 'python3 +-( |$)|python3 "\$AI_VAULT_HOME' "$root"/bin/ai-sandbox "$root"/shell/ai-sandbox.zsh "$root"/install.sh; then
  fail 'host-side python3 without -I'
fi
print 'PASS: modules planted in a project never run on the host'

# 2. Every change that lets host Git run a program is reported.
fingerprint() { "$root/bin/ai-sandbox" git-fingerprint "$1"; }
new_repo() {
  rm -rf "$tmp/repo"
  mkdir -p "$tmp/repo/.git/hooks" "$tmp/repo/.git/objects" "$tmp/repo/.git/refs" "$tmp/repo/src"
  print 'ref: refs/heads/main' > "$tmp/repo/.git/HEAD"
  print '[core]\n\tbare = false\n\thooksPath = tools/hooks\n[include]\n\tpath = ../shared.gitconfig' > "$tmp/repo/.git/config"
  mkdir -p "$tmp/repo/tools/hooks" "$tmp/repo/.git/modules/lib/a/objects" "$tmp/repo/.git/worktrees/w" "$tmp/repo/.husky"
  print 'exit 0' > "$tmp/repo/tools/hooks/pre-commit"
  print 'exit 0' > "$tmp/repo/.husky/pre-commit"
  print '[user]' > "$tmp/repo/shared.gitconfig"
  for d in modules/lib/a worktrees/w; do
    print x > "$tmp/repo/.git/$d/HEAD"
    print '[core]' > "$tmp/repo/.git/$d/config"
  done
}
detects() {
  local name="$1" before after
  new_repo
  cd "$tmp/repo"
  before=$(fingerprint "$PWD")
  eval "$2"
  after=$(fingerprint "$PWD") || fail "the check crashed: $name"
  [[ "$before" != "$after" ]] || fail "not detected: $name"
}
detects 'config'                 'print x >> .git/config'
detects 'new hook'               'print x > .git/hooks/pre-push'
detects 'hook made executable'   'chmod +x tools/hooks/pre-commit'
detects 'core.hooksPath folder'  'print x >> tools/hooks/pre-commit'
detects 'husky hook'             'print x >> .husky/pre-commit'
detects 'included config'        'print x >> shared.gitconfig'
detects 'config.worktree'        'print x > .git/config.worktree'
detects 'commondir redirect'     'print ../evil > .git/commondir'
detects 'submodule config'       'print x >> .git/modules/lib/a/config'
detects 'submodule hook'         'mkdir .git/modules/lib/a/hooks; print x > .git/modules/lib/a/hooks/post-checkout'
detects 'worktree config'        'print x >> .git/worktrees/w/config'
detects 'nested repository'      'mkdir -p src/x/.git; print x > src/x/.git/config'
detects 'other letter case'      'mkdir -p src/x/.GIT; print x > src/x/.GIT/config'
detects '.git pointer file'      'print "gitdir: ../evil" > src/.git'
detects 'bare repository'        'mkdir -p b/objects b/refs; print x > b/HEAD; print x > b/config'
detects '.git replaced by file'  'mv .git moved; print "gitdir: moved" > .git'
detects 'hooks replaced by link' 'mv .git/hooks h; ln -s ../h .git/hooks'
mkdir "$tmp/empty"
before=$(fingerprint "$tmp/empty")
mkdir -p "$tmp/empty/.git"
print '[core]' > "$tmp/empty/.git/config"
[[ "$before" != "$(fingerprint "$tmp/empty")" ]] || fail 'not detected: repository created in a plain folder'

# Normal work is quiet.
new_repo
cd "$tmp/repo"
before=$(fingerprint "$PWD")
print x > src/main.c; print x > .git/index; print x > .git/objects/ab; print x > .git/refs/main; print x > .git/hooks/a.sample
[[ "$before" == "$(fingerprint "$PWD")" ]] || fail 'a normal commit was reported'
# A guest cannot hang the host with a FIFO or an endless device.
mkfifo .git/hooks/fifo
ln -s /dev/zero .git/hooks/zero
python3 -I - "$root/bin/ai-sandbox" "$PWD" <<'PY' || fail 'the fingerprint hangs on special files'
import subprocess, sys
subprocess.run([sys.argv[1], 'git-fingerprint', sys.argv[2]], timeout=20, check=True, stdout=subprocess.DEVNULL)
PY
out=$(_ai_vault_git_warn "$PWD" "$before" "$(_ai_vault_git_state "$PWD" after)" 2>&1)
[[ "$out" == *WARNING* && "$out" == *'.git/hooks/fifo'* ]] || fail 'the warning does not name the file'
[[ -z "$(_ai_vault_git_warn "$PWD" "$before" "$before" 2>&1)" ]] || fail 'warning without a change'
touch $'.git/hooks/a\033]0;x\007'
[[ "$(fingerprint "$PWD")" != *$'\033'* ]] || fail 'a file name can send terminal commands'
print 'PASS: Git config, hooks, pointers, submodules and new repositories are watched; normal commits are quiet'

# 3. Sensitive folders are refused, normal projects are not.
refuses() { if _ai_vault_check_safe_dir "$1" test "${2:-copy}" 2>/dev/null; then fail "exposed $1 (${2:-copy})"; fi; }
for dir in / "$HOME" "$tmp" "$HOME/.ssh" "$HOME/.ssh/keys" "$HOME/.aws" "$HOME/Library" "$HOME/Library/Keychains" "$AI_VAULT_VOL"; do
  refuses "$dir"
done
[[ ! -d "$HOME/.SSH" ]] || refuses "$HOME/.SSH"
refuses "$root" live
refuses "$root/shell" live
refuses "${root:h}" live
mkdir "$HOME/code/a:b"
refuses "$HOME/code/a:b" live
_ai_vault_check_safe_dir "$HOME/code/a:b" test copy
_ai_vault_check_safe_dir "$HOME/code/app" test live
_ai_vault_check_safe_dir "$root" test copy
print 'PASS: credential folders, parents of home, the vault and the live installation are refused'
