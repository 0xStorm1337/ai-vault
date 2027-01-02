#!/usr/bin/env bash
# tests/verify.sh: Automated security & functional verification suite for ai-vault.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0
FAIL=0

pass() { printf "\033[32mPASS\033[0m %s\n" "$1"; PASS=$((PASS + 1)); }
fail() { printf "\033[31mFAIL\033[0m %s\n" "$1"; FAIL=$((FAIL + 1)); }

RSYNC_BIN=$("$REPO_ROOT/bin/ai-sandbox" rsync-path)
"$RSYNC_BIN" --version
"$REPO_ROOT/bin/ai-sandbox" check-rsync && pass "supported rsync version" || fail "supported rsync version"
echo "=== 1. Syntax & Static Checks ==="
zsh -n "$REPO_ROOT/shell/ai-sandbox.zsh" && pass "shell/ai-sandbox.zsh syntax" || fail "shell/ai-sandbox.zsh syntax"
bash -n "$REPO_ROOT/bin/ai-sandbox" && pass "bin/ai-sandbox syntax" || fail "bin/ai-sandbox syntax"
bash -n "$REPO_ROOT/install.sh" && pass "install.sh syntax" || fail "install.sh syntax"
python3 -m py_compile "$REPO_ROOT/bin/ai-proxy" && pass "bin/ai-proxy Python compile" || fail "bin/ai-proxy Python compile"
python3 -m py_compile "$REPO_ROOT/bin/ai-vault-git-fingerprint.py" && pass "Git check Python compile" || fail "Git check Python compile"
python3 -m py_compile "$REPO_ROOT/bin/ai-vault-stage.py" && pass "stage helper Python compile" || fail "stage helper Python compile"
python3 -m py_compile "$REPO_ROOT/bin/ai_vault_activity.py" "$REPO_ROOT/bin/ai_vault_actions.py" "$REPO_ROOT/bin/ai-vault-ui.py" && pass "activity log and dashboard Python compile" || fail "activity log and dashboard Python compile"
jq empty "$REPO_ROOT/iterm2/ai-sandbox.json" && pass "iterm2/ai-sandbox.json valid JSON" || fail "iterm2/ai-sandbox.json valid JSON"

python3 "$REPO_ROOT/tests/verify-rsync.py" && pass "rsync version boundaries" || fail "rsync version boundaries"
for check in host-guard lazy-rsync tmp-return copy pull excludes rebind golden oc macos ssh; do
  zsh "$REPO_ROOT/tests/verify-$check.zsh" && pass "$check regression" || fail "$check regression"
done
zsh "$REPO_ROOT/tests/verify-network.zsh" && pass "network regression" || fail "network regression"
python3 "$REPO_ROOT/tests/verify-live-guard.py" && pass "live-mount guard and switches" || fail "live-mount guard and switches"
python3 "$REPO_ROOT/tests/verify-gate.py" && pass "web gate" || fail "web gate"
python3 "$REPO_ROOT/tests/verify-update.py" && pass "dashboard ends after an update" || fail "dashboard ends after an update"
zsh "$REPO_ROOT/tests/verify-protection.zsh" && pass "protection session wiring" || fail "protection session wiring"
zsh "$REPO_ROOT/tests/verify-lock.zsh" && pass "lock regression" || fail "lock regression"

echo ""
echo "=== 2. Credential Proxy Security Tests (ai-proxy) ==="
python3 - "$REPO_ROOT/bin/ai-proxy" <<'PY' && pass "ai-proxy auth, allowlist (401/403), header injection & query-key stripping" || fail "ai-proxy security tests"
import http.client, http.server, json, os, subprocess, sys, tempfile, threading, time

proxy_bin = sys.argv[1]
received = []

class MockUpstream(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args): pass
    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(length).decode("utf-8", errors="replace")
        received.append({
            "path": self.path,
            "headers": {k.lower(): v for k, v in self.headers.items()},
            "body": body,
        })
        resp = json.dumps({"ok": True, "path": self.path}).encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(resp)))
        self.end_headers()
        self.wfile.write(resp)

mock = http.server.ThreadingHTTPServer(("127.0.0.1", 0), MockUpstream)
mock_port = mock.server_address[1]
t = threading.Thread(target=mock.serve_forever, daemon=True)
t.start()

cap_token = "ai_cap_test_token_0123456789abcdef"
ready_fd, ready_path = tempfile.mkstemp(prefix="ai-proxy-test-")
os.close(ready_fd)
os.unlink(ready_path)

env = os.environ.copy()
env["AI_PROXY_CAP_TOKEN"] = cap_token
env["AI_PROXY_KEY_ANTHROPIC_API_KEY"] = "sk-ant-REAL-SECRET-123"
env["AI_PROXY_KEY_OPENAI_API_KEY"] = "sk-openai-REAL-SECRET-456"
env["AI_PROXY_KEY_GEMINI_API_KEY"] = "AIza-REAL-SECRET-789"

proc = subprocess.Popen(
    [
        sys.executable, proxy_bin,
        "--bind", "127.0.0.1", "--port", "0",
        "--ready-file", ready_path,
        "--upstream-override", f"anthropic=http://127.0.0.1:{mock_port}",
        "--upstream-override", f"openai=http://127.0.0.1:{mock_port}",
        "--upstream-override", f"gemini=http://127.0.0.1:{mock_port}",
    ],
    env=env,
    stdout=subprocess.PIPE,
    stderr=subprocess.PIPE,
)

try:
    for _ in range(60):
        if os.path.exists(ready_path) and os.path.getsize(ready_path) > 0:
            break
        time.sleep(0.05)
    info = json.load(open(ready_path))
    port = info["port"]

    def req(method, path, headers=None, body=b""):
        c = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
        c.request(method, path, body=body, headers=headers or {})
        r = c.getresponse()
        data = r.read()
        c.close()
        return r.status, data

    # 1. Missing token -> 401
    st, _ = req("POST", "/anthropic/v1/messages", {}, b"{}")
    assert st == 401, f"Expected 401 without token, got {st}"

    # 2. Wrong token -> 401
    st, _ = req("POST", "/anthropic/v1/messages", {"x-api-key": "wrong"}, b"{}")
    assert st == 401, f"Expected 401 with wrong token, got {st}"

    # 3. Disallowed endpoints -> 403
    for m, p in [
        ("GET", "/anthropic/v1/models"),
        ("POST", "/openai/v1/files"),
        ("DELETE", "/anthropic/v1/messages"),
        ("POST", "/anthropic/v1/../v1/messages"),
        ("GET", "/unknown/v1/messages"),
    ]:
        st, _ = req(m, p, {"x-api-key": cap_token}, b"{}")
        assert st == 403, f"Expected 403 for {m} {p}, got {st}"

    # 4. Allowed Anthropic -> real x-api-key injected, cap token stripped
    st, _ = req("POST", "/anthropic/v1/messages", {"x-api-key": cap_token, "Content-Type": "application/json"}, b'{"hi":1}')
    assert st == 200, f"Expected 200 for Anthropic, got {st}"
    last = received[-1]
    assert last["headers"].get("x-api-key") == "sk-ant-REAL-SECRET-123", last
    assert cap_token not in str(last["headers"]), "Capability token leaked!"

    # 5. Allowed OpenAI -> real Bearer injected
    st, _ = req("POST", "/openai/v1/responses", {"Authorization": f"Bearer {cap_token}"}, b'{"hi":2}')
    assert st == 200, f"Expected 200 for OpenAI, got {st}"
    last = received[-1]
    assert last["headers"].get("authorization") == "Bearer sk-openai-REAL-SECRET-456", last

    # 6. Allowed Gemini with ?key= -> query key stripped, x-goog-api-key injected
    st, _ = req("POST", f"/gemini/v1beta/models/gemini-2.5-pro:streamGenerateContent?key={cap_token}&alt=sse", {}, b'{}')
    assert st == 200, f"Expected 200 for Gemini, got {st}"
    last = received[-1]
    assert last["headers"].get("x-goog-api-key") == "AIza-REAL-SECRET-789", last
    assert "key=" not in last["path"], f"Query key leaked in path: {last['path']}"
    assert "alt=sse" in last["path"], f"Non-key query param lost: {last['path']}"
finally:
    proc.terminate()
    proc.wait(timeout=5)
    mock.shutdown()
    if os.path.exists(ready_path):
        os.unlink(ready_path)
PY
python3 "$REPO_ROOT/tests/verify-proxy-limits.py" && pass "ai-proxy against a hostile guest" || fail "ai-proxy against a hostile guest"
python3 "$REPO_ROOT/tests/verify-services.py" && pass "GitHub and custom services: opt-in, default-deny" || fail "GitHub and custom services"
zsh "$REPO_ROOT/tests/verify-services.zsh" && pass "vault --github/--service session wiring" || fail "vault --github/--service session wiring"
zsh "$REPO_ROOT/tests/verify-app.zsh" && pass "ai-vault app" || fail "ai-vault app"
python3 "$REPO_ROOT/tests/verify-activity.py" && pass "activity log and dashboard" || fail "activity log and dashboard"
python3 "$REPO_ROOT/tests/verify-logs.py" && pass "activity log settings and deletion" || fail "activity log settings and deletion"
python3 "$REPO_ROOT/tests/verify-actions.py" && pass "dashboard buttons" || fail "dashboard buttons"
zsh "$REPO_ROOT/tests/verify-activity.zsh" && pass "activity log of vault and ai-tmp sessions" || fail "activity log of vault and ai-tmp sessions"

echo ""
echo "=== 3. Ephemeral MicroVM (ai-tmp) Isolation, Proxy Reachability & Copy Mode ==="
if command -v container >/dev/null 2>&1 && container system status >/dev/null 2>&1; then
  zsh -c "
    source '$REPO_ROOT/shell/ai-sandbox.zsh'
    set -e
    ver=\$(ai-tmp --no-proxy shell -c 'opencode --version')
    echo \"  ai-tmp opencode: \$ver\"
    [[ \"\$ver\" == *\"2.\"* ]]
  " && pass "ai-tmp runs OpenCode v2" || fail "ai-tmp OpenCode v2"

  zsh -s "$REPO_ROOT" <<'ZSH' && pass "ai-tmp reaches host ai-proxy with capability token (zero raw key in guest)" || fail "ai-tmp proxy reachability"
    source "$1/shell/ai-sandbox.zsh"
    set -e
    export AI_PROXY_KEY_OPENAI_API_KEY='sk-host-only-secret-never-in-guest'
    out=$(ai-tmp shell -c '
      echo "ENV_KEY=$OPENAI_API_KEY"
      echo "ENV_URL=$OPENAI_BASE_URL"
      base="${OPENAI_BASE_URL%/openai/v1}"
      curl -fsS -H "Authorization: Bearer $OPENAI_API_KEY" "$base/_health"
    ')
    echo "$out"
    echo "$out" | grep -q 'ENV_KEY=ai_cap_'
    ! echo "$out" | grep -q 'sk-host-only-secret'
    echo "$out" | grep -q '"status": "ok"'
ZSH

  zsh -c "
    source '$REPO_ROOT/shell/ai-sandbox.zsh'
    set -e
    tdir=\$(mktemp -d \"\$HOME/tmp-ai-verify-copy.XXXXXX\")
    trap 'rm -rf \"\$tdir\"' EXIT
    cd \"\$tdir\"
    git init -q
    echo 'original' > file.txt
    echo '#!/bin/sh' > .git/hooks/pre-push
    out=\$(ai-tmp --copy --no-proxy shell -c '
      test ! -f /workspace/.git/hooks/pre-push
      echo modified > /workspace/file.txt
    ')
    # Host file must remain untouched!
    [[ \"\$(cat \"\$tdir/file.txt\")\" == \"original\" ]]
    # Cleanup staged dir printed by ai-tmp --copy
    staged=\$(echo \"\$out\" | awk '/Staged copy kept at:/{print \$NF}')
    [[ -n \"\$staged\" && -d \"\$staged\" ]] && rm -rf \"\$staged\"
  " && pass "ai-tmp --copy strips .git/hooks and isolates host files" || fail "ai-tmp --copy isolation"
else
  echo "SKIP: Apple container service not running"
fi

echo ""
echo "=== 4. Per-Project Vault VM, Rosetta, Copy/Pull & .git/hooks Warning ==="
if [[ -d "${AI_VAULT_VOL:-/Volumes/AIVault}" ]]; then
  zsh -c "
    source '$REPO_ROOT/shell/ai-sandbox.zsh'
    set -e
    tdir=\$(mktemp -d \"\$HOME/tmp-ai-vault-test.XXXXXX\")
    vm=\"\$('$REPO_ROOT/bin/ai-sandbox' vm-name \"\$tdir\")\"
    cleanup() {
      LIMA_HOME=\"\$AI_VAULT_LIMA\" limactl stop \"\$vm\" >/dev/null 2>&1 || true
      LIMA_HOME=\"\$AI_VAULT_LIMA\" limactl delete \"\$vm\" >/dev/null 2>&1 || true
      rm -rf \"\$tdir\"
    }
    trap cleanup EXIT

    cd \"\$tdir\"
    git init -q
    echo 'hello' > app.txt

    # Test copy mode + proxy tunnel + Rosetta
    export AI_PROXY_KEY_ANTHROPIC_API_KEY='sk-ant-host-only-secret'
    out=\$(vault --copy bash -lc '
      set -e
      pwd
      opencode --version
      echo \"CAP=\$ANTHROPIC_API_KEY\"
      base=\"\${ANTHROPIC_BASE_URL%/anthropic}\"
      curl -fsS -H \"x-api-key: \$ANTHROPIC_API_KEY\" \"\$base/_health\"
      echo \"from-copy-vm\" > /workspace/newfile.txt
      mkdir -p /workspace/.git/hooks && echo \"evil\" > /workspace/.git/hooks/pre-push
    ')
    echo \"\$out\"
    echo \"\$out\" | grep -q '^/workspace$'
    echo \"\$out\" | grep -q 'opencode v2'
    echo \"\$out\" | grep -q 'CAP=ai_cap_'
    ! echo \"\$out\" | grep -q 'sk-ant-host-only-secret'
    echo \"\$out\" | grep -q '\"status\": \"ok\"'

    # Confirm zero host mounts in copy mode
    mnt=\$(LIMA_HOME=\"\$AI_VAULT_LIMA\" limactl list --json \"\$vm\" | jq -r '.config.mounts // empty')
    [[ -z \"\$mnt\" || \"\$mnt\" == \"null\" || \"\$mnt\" == \"[]\" ]]

    # Confirm Rosetta is enabled in cloned VM config
    ros=\$(LIMA_HOME=\"\$AI_VAULT_LIMA\" limactl list --json \"\$vm\" | jq -r '.config.vmOpts.vz.rosetta.enabled')
    [[ \"\$ros\" == \"true\" ]]

    # Test vault-pull: brings newfile.txt, excludes .git/hooks/pre-push!
    pdir=\"\$tdir/.vault-pull-test\"
    vault-pull \"\$pdir\"
    [[ -f \"\$pdir/files/newfile.txt\" ]]
    [[ ! -e \"\$pdir/files/.git\" ]]
    [[ ! -e \"\$tdir/newfile.txt\" ]]

    # Test live-mount .git/hooks tamper warning
    warn=\$(vault --rebind --no-proxy bash -lc 'echo tampered > .git/hooks/pre-push' 2>&1)
    echo \"\$warn\" | grep -q 'WARNING: .git/config or .git/hooks changed'
  " && pass "Per-project Vault VM (Rosetta, ssh -R proxy, --copy/vault-pull, .git/hooks warning)" || fail "Per-project Vault VM tests"
else
  echo "SKIP: /Volumes/AIVault is currently locked (unlock vault to run Vault VM tests)"
fi

echo ""
echo "========================================="
echo "Results: $PASS passed, $FAIL failed"
echo "========================================="
[[ "$FAIL" -eq 0 ]]
