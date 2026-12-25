#!/bin/zsh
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
export AI_VAULT_VOL="$volume" AI_VAULT_LIMA="$volume/lima" AI_VAULT_MODE=project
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
  case_run "$launcher-rebind" "$launcher" --name linux-test --no-proxy --rebind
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
case_run remove vault-rm linux-test
[[ ${failed:-0} == 0 ]]
print 'PASS: explicit rebind, copy re-entry, live, clone, stop, remove and oc'
