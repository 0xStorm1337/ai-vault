#!/bin/zsh
# vault-ssh publishes an SSH host only for a running, isolated copy.
set -eu
root="${0:A:h:h}"
tmp=$(mktemp -d)
tmp=${tmp:A}
trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp/home" AI_VAULT_VOL="$tmp/volume" AI_VAULT_LIMA="$tmp/volume/lima" AI_VAULT_MODE=project
source "$root/shell/ai-sandbox.zsh"
fail() { print -u2 -- "FAIL: $1"; exit 1; }
vm="$AI_VAULT_LIMA/linux-test"
mkdir -p "$HOME/.ssh" "$vm" "$tmp/bin"
print 'Host lima-linux-test\n  HostName 127.0.0.1\n  Port 60022\n  User guest\n  ForwardAgent yes' > "$vm/ssh.config"
cat > "$tmp/bin/limactl" <<'SH'
#!/bin/sh
cat "$FAKE_VM"
SH
chmod +x "$tmp/bin/limactl"
export PATH="$tmp/bin:$PATH" FAKE_VM="$tmp/vm.json"
state() { print -r -- "{\"status\":\"$1\",\"config\":{\"os\":\"Linux\",\"mounts\":$2}}" > "$FAKE_VM"; }
host="$HOME/.ssh/ai-vault/linux-test.config"
run() { vault-ssh --name linux-test "$@"; }

state Running '[]'
run >/dev/null 2>&1 && fail 'accepted a VM without an isolated copy'
print /project > "$vm/.copy-source"
state Running '[{"location":"/project"}]'
run >/dev/null 2>&1 && fail 'accepted a live mount'
state Stopped '[]'
run >/dev/null 2>&1 && fail 'accepted a stopped VM'
[[ ! -e "$host" ]] || fail 'a refused VM left an SSH host'

# A sealed VM (the default start) has no way out once its vault session has ended.
state Running '[]'
print $$ > "$vm/ha.pid"
_ai_vault_host_process linux-test > "$vm/ai-vault-offline"
out=$(run 2>&1) && fail 'accepted a sealed VM, where the app has no internet'
[[ "$out" == *'AI_VAULT_LIVE_SWITCH=off'* ]] || fail 'no way out is named for a sealed VM'
[[ ! -e "$host" ]] || fail 'a sealed VM left an SSH host'
rm "$vm/ai-vault-offline"

state Running '[]'
out=$(run)
[[ "$out" == *'Include ai-vault/*.config'* ]] || fail 'the setup line is not shown'
resolved=$(ssh -G -F "$host" lima-linux-test 2>/dev/null)
for line in 'hostname 127.0.0.1' 'port 60022' 'user guest' 'forwardagent no' 'forwardx11 no'; do
  grep -qix -- "$line" <<<"$resolved" || fail "ssh does not resolve: $line"
done
print 'Include ai-vault/*.config' > "$HOME/.ssh/config"
[[ "$(run)" != *'Add this line once'* ]] || fail 'the setup line is repeated'

rm "$vm/ssh.config"  # A locked vault.
resolved=$(ssh -G -F "$host" lima-linux-test 2>/dev/null)
grep -qix 'hostname vault-is-locked.invalid' <<<"$resolved" || fail 'a locked vault leaves a name that can resolve'

run --remove >/dev/null
[[ ! -e "$host" ]] || fail 'the SSH host was not removed'
print 'PASS: vault-ssh publishes only running isolated copies, without forwarding'
