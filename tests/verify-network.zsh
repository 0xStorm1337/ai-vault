#!/bin/zsh
export AI_VAULT_LIVE_SWITCH=off AI_VAULT_SETTINGS=/nonexistent/settings.json  # not the settings of this Mac
set -eu
source "${0:A:h:h}/shell/ai-sandbox.zsh"
loopback=true
vm_type=vz
network=none
integer edits=0
limactl() {
  case "$1" in
    list) jq -n --arg kind "$vm_type" --argjson loopback "$loopback" --arg network "$network" '
      .config.vmType=$kind | .config.networkOpts.hostLoopback=$loopback |
      .config.networks=(if $network == "none" then [] else [{lima:$network}] end)
    ' ;;
    edit) edits+=1; loopback=false ;;
    *) return 1 ;;
  esac
}
if _ai_vault_network_ready test-vm Running; then exit 1; fi
(( edits == 0 ))
_ai_vault_network_ready test-vm Stopped
(( edits == 1 ))
[[ "$loopback" == false ]]
_ai_vault_network_ready test-vm Running
(( edits == 1 ))
vm_type=qemu
if _ai_vault_network_ready test-vm Stopped; then exit 1; fi
vm_type=vz network=user-v2
if _ai_vault_network_ready test-vm Stopped; then exit 1; fi
print 'PASS: running legacy VM refused, stopped config hardened, unsupported networks refused'

python3 - "$AI_VAULT_HOME/bin/ai-sandbox" <<'PYTEST'
import os, subprocess, sys, tempfile
from pathlib import Path
with tempfile.TemporaryDirectory() as directory:
    fake = Path(directory) / 'limactl'
    for version, expected in [('2.2.9', False), ('2.3.0', True), ('2.3.1', True), ('3.0.0', True), ('unknown', False)]:
        fake.write_text('#!/bin/sh\necho "limactl version '+version+'"\n')
        fake.chmod(0o700)
        result = subprocess.run([sys.argv[1], 'check-lima'],
            env={**os.environ, 'PATH': directory+':'+os.environ['PATH']}, capture_output=True)
        assert (result.returncode == 0) == expected, version
print('PASS: Lima version gate boundaries')
PYTEST

# Exercise vault itself. The shell and the check-lima subprocess share this fake.
unfunction limactl
_iterm_set_profile() { :; }
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/project" "$tmp/volume"  # Apart: the vault itself is refused as a project.
cd -P "$tmp/project"
export PATH="$PWD:$PATH" AI_VAULT_VOL="${PWD:h}/volume" AI_VAULT_LIMA="${PWD:h}/volume/lima"
cat > limactl <<'SH'
#!/bin/sh
case "$1 $2" in
  '--version ') echo "limactl version $VERSION" ;;
  'list -q') echo test-vm ;;
  'list -f') echo "$STATE" ;;
  'list --json')
    loopback=true
    if test -f hardened; then loopback=false; fi
    jq -n --argjson enabled "$loopback" --arg dir "$PWD" '
      .config.os="Linux" | .config.vmType="vz" | .config.networkOpts.hostLoopback=$enabled |
      .config.mounts=[{location:$dir}]' ;;
  *)
    echo "$*" >> calls
    if test "$1 $3 $4" = 'edit --set .networkOpts.hostLoopback=false'; then
      touch hardened
    fi ;;
esac
SH
chmod +x limactl
export STATE=Running VERSION=2.3.1
: > calls
if vault --name test-vm --no-proxy true 2>err; then exit 1; fi
grep -q 'Stop test-vm explicitly' err
[[ ! -s calls ]]
STATE=Stopped VERSION=2.2.9
if vault --name test-vm --no-proxy true 2>err; then exit 1; fi
grep -q 'requires Lima' err
[[ ! -s calls ]]
VERSION=2.3.1
vault --name test-vm --no-proxy true
[[ -f hardened ]]
[[ "$(awk '/hostLoopback=false/{print "harden"} /^start |^shell /{print $1}' calls)" == $'harden\nstart\nshell' ]]
print 'PASS: vault rejects running legacy guests and Lima 2.2, hardens before start'
