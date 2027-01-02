#!/bin/zsh
export AI_VAULT_LIVE_SWITCH=off AI_VAULT_SETTINGS=/nonexistent/settings.json  # not the settings of this Mac
set -eu
source "${0:A:h:h}/shell/ai-sandbox.zsh"
tmp=$(mktemp -d)
tmp=${tmp:A}
sandbox="$tmp"
trap 'rm -rf "$sandbox"' EXIT
volume="$tmp/volume"
tmp="$tmp/project"  # Apart: the vault itself is refused as a project.
mkdir "$volume" "$tmp"
cd "$tmp"
export HOME="$sandbox/home" AI_VAULT_VOL="$volume" AI_VAULT_LIMA="$volume/lima" AI_VAULT_MODE=project
mkdir -p "$AI_VAULT_LIMA/linux-test"
_iterm_set_profile() { :; }
_ai_vault_copy_workspace() { :; }
cat > limactl <<'SH'
#!/bin/sh
echo "$*" >> calls
case "$*" in
 --version) echo "limactl version 2.3.1";;
 'list -q') echo vault-base; test -e missing || echo linux-test;;
 'list -f '*vault-base) echo Stopped;;
 'list -f '*) cat state;;
 'list --json '*) jq -nc --arg m "$(cat mount)" '{config:{os:"Linux",vmType:"vz",networkOpts:{hostLoopback:false},mounts:(if $m=="" then [] else [{location:$m}] end)}}';;
 'edit '*--mount-only*) echo "$4" | sed 's/:w$//' > mount;;
 'stop '*) echo Stopped > state;;
 'start '*) echo Running > state;;
 'clone '*) echo Stopped > state;;
esac
SH
chmod +x limactl
export PATH="$tmp:$PATH"
marker="$AI_VAULT_LIMA/linux-test/.copy-source"
print "$PWD" > "$marker"
case_run() {
  local scenario=$1
  shift
  : > calls
  "$@" >/dev/null
  if [[ -n "${TRACE:-}" ]]; then
    print "== $scenario =="
    sed "s|$tmp|PROJECT|g" calls
  fi
}
for launcher in vault oc; do
  for st in Running Stopped; do
    print "$st" > state; : > mount; : > calls
    if "$launcher" --name linux-test --no-proxy >/dev/null 2>&1 || grep -Eq '^(stop|edit|start) ' calls; then
      echo "FAIL: $launcher $st silently exposed host"; failed=1
    fi
  done
  print Running > state; : > mount
  case_run "$launcher-copy" "$launcher" --name linux-test --no-proxy --copy
  grep -q '^shell --workdir /workspace' calls
  if grep -Eq '^(stop|edit|start) ' calls; then exit 1; fi
  mkdir -p "$HOME/.ssh/ai-vault" && : > "$HOME/.ssh/ai-vault/linux-test.config"
  # A failed alias removal must not let a live mount start.
  rm() {
    if [[ "$*" == "-f $HOME/.ssh/ai-vault/linux-test.config" ]]; then return 1; fi
    command rm "$@"
  }
  : > calls
  if "$launcher" --name linux-test --no-proxy --rebind >/dev/null 2>&1; then
    echo "FAIL: $launcher continued after SSH alias removal failed"; exit 1
  fi
  if grep -Eq '^(edit|start) ' calls; then echo "FAIL: live mount started with stale SSH alias"; exit 1; fi
  unfunction rm
  print Running > state; : > mount
  case_run "$launcher-rebind" "$launcher" --name linux-test --no-proxy --rebind
  [[ ! -e "$HOME/.ssh/ai-vault/linux-test.config" ]] || { echo "FAIL: $launcher kept the SSH host of a live mount"; exit 1; }
  grep -q '^stop ' calls && grep -q '^start ' calls || exit 1
  [[ "$(cat mount)" == "$PWD" ]]
  case_run "$launcher-live" "$launcher" --name linux-test --no-proxy
  grep -q '^shell ' calls
done
print Stopped > state
case_run stopped vault --name linux-test --no-proxy
grep -q '^start ' calls
unlink "$marker"; touch missing; : > mount
case_run clone vault --name linux-test --no-proxy
grep -q '^clone vault-base linux-test ' calls
[[ "$(cat mount)" == "$PWD" ]]
case_run stop vault-stop linux-test
# Only an existing, broken VM is force-stopped, and it is never deleted.
for st in Running Stopped; do
  print "$st" > state; : > calls
  if vault-repair linux-test >/dev/null 2>&1 || grep -q '^stop ' calls; then echo "FAIL: repaired a $st VM"; exit 1; fi
done
unlink missing; print Broken > state; : > calls
if vault --name linux-test --no-proxy >/dev/null 2>&1 || grep -Eq '^(stop|edit|start|shell) ' calls; then echo "FAIL: used a broken VM"; exit 1; fi
for bad in '' --all other 'linux-test other'; do
  if vault-repair "$bad" >/dev/null 2>&1 || grep -q '^stop ' calls; then echo "FAIL: repair accepted '$bad'"; exit 1; fi
done
case_run repair vault-repair linux-test
grep -qx 'stop --force linux-test' calls
[[ "$(cat state)" == Stopped ]]
if grep -Eq '^(delete|edit|start) ' calls; then exit 1; fi
case_run remove vault-rm linux-test
[[ ${failed:-0} == 0 ]]
print 'PASS: explicit rebind, copy re-entry, live, clone, stop, repair, remove and oc'
