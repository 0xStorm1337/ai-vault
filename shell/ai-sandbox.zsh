# ============================================================
# ai-vault: Isolated Local AI Environments on Apple Silicon
# https://github.com/0xStorm1337/ai-vault
# ============================================================

# Resolve repo root cleanly from the sourced file's location
export AI_VAULT_HOME="${${(%):-%x}:A:h:h}"
export AI_VAULT_BUNDLE="${AI_VAULT_BUNDLE:-$HOME/.ai-vault.sparsebundle}"
export AI_VAULT_VOL="${AI_VAULT_VOL:-/Volumes/AIVault}"
export AI_VAULT_LIMA="${AI_VAULT_LIMA:-$AI_VAULT_VOL/lima}"
export AI_VAULT_MODE="${AI_VAULT_MODE:-project}"   # "project" (default) or "shared"

# Resolve lazily so sourcing the integration does not start another process.
_ai_vault_rsync() {
  if [[ -z "${AI_VAULT_RSYNC:-}" ]]; then
    local binary
    binary=$("$AI_VAULT_HOME/bin/ai-sandbox" rsync-path) || return 1
    export AI_VAULT_RSYNC="$binary"
  fi
  "$AI_VAULT_RSYNC" "$@"
}

# Hardware-aware VM resource defaults (override via env vars if desired)
_ai_vault_detect_sizing() {
  local ram_gb
  ram_gb=$(sysctl -n hw.memsize 2>/dev/null | awk '{printf "%.0f", $1/1024/1024/1024}')
  ram_gb=${ram_gb:-16}
  if (( ram_gb >= 64 )); then
    : "${AI_VAULT_CPUS:=6}" "${AI_VAULT_MEMORY:=12}" "${AI_VAULT_DISK:=100}"
    : "${AI_TMP_CPUS:=6}"   "${AI_TMP_MEMORY:=8g}"
  elif (( ram_gb >= 32 )); then
    : "${AI_VAULT_CPUS:=4}" "${AI_VAULT_MEMORY:=6}"  "${AI_VAULT_DISK:=80}"
    : "${AI_TMP_CPUS:=4}"   "${AI_TMP_MEMORY:=4g}"
  else
    : "${AI_VAULT_CPUS:=4}" "${AI_VAULT_MEMORY:=4}"  "${AI_VAULT_DISK:=60}"
    : "${AI_TMP_CPUS:=4}"   "${AI_TMP_MEMORY:=4g}"
  fi
  export AI_VAULT_CPUS AI_VAULT_MEMORY AI_VAULT_DISK AI_TMP_CPUS AI_TMP_MEMORY
}
_ai_vault_detect_sizing

# Auto-switch iTerm2 profile (subtle tint + tiny corner badge)
_iterm_set_profile() {
  local profile="$1"
  [[ "$TERM_PROGRAM" == "iTerm.app" || -n "$ITERM_SESSION_ID" ]] || return 0
  [[ -t 1 ]] || return 0
  if [[ -n "$TMUX" ]]; then
    printf '\033Ptmux;\033\033]1337;SetProfile=%s\007\033\\' "$profile"
  else
    printf '\033]1337;SetProfile=%s\007' "$profile"
  fi
}

# True if $2 is $1 or lies below it. -ef also matches paths typed in another letter case.
_ai_vault_contains() {
  local inner="${2:A}"
  until [[ "$inner" -ef "$1" ]]; do
    [[ "$inner" != / ]] || return 1
    inner="${inner:h}"
  done
}

# Host isolation guardrail: refuse /, ~ and everything above it, credential folders and the vault itself.
# The third argument "live" adds the rules for a writable mount.
_ai_vault_check_safe_dir() {
  local dir="$1" private unsafe=0
  local label="${2:-AI sandbox}"
  if [[ "$dir" == "/" ]] || _ai_vault_contains "$dir" "$HOME" || _ai_vault_contains "$dir" "$AI_VAULT_VOL" ||
     [[ "$dir" -ef "$HOME/Library" ]]; then
    unsafe=1
  fi
  for private in .ssh .aws .azure .gnupg .kube .docker .config/gcloud .config/gh .config/op Library/Keychains; do
    if _ai_vault_contains "$HOME/$private" "$dir"; then unsafe=1; fi
  done
  if (( unsafe )); then
    print -ru2 -- "Refusing to expose ${(V)dir} into $label (host isolation guardrail). cd into a project directory first."
    return 1
  fi
  if [[ "${3:-}" == live ]]; then
    # Your shell loads this code on every start, so a guest that can edit it controls the Mac.
    if _ai_vault_contains "$dir" "$AI_VAULT_HOME" || _ai_vault_contains "$AI_VAULT_HOME" "$dir"; then
      echo "Refusing to live-mount the ai-vault installation into $label: your Mac runs this code. Use --copy." >&2
      return 1
    fi
    # Mount options are written as path:option, so a colon could change what is mounted.
    if [[ "$dir" == *[:[:cntrl:]]* ]]; then
      print -ru2 -- "Refusing to mount ${(V)dir}: the path contains a colon or a control character. Rename it or use --copy."
      return 1
    fi
  fi
  # A guest must never be able to create or edit the service rules, not even in a session that does not
  # use them. -ef also matches a path typed in another letter case; (Nl+1) finds hard links.
  local rules="${AI_VAULT_SERVICES:-$HOME/.config/ai-vault/services.json}"
  rules="${rules:A}"
  local -a linked=("$rules"(Nl+1))
  local parent="${rules:h}"
  while [[ "$parent" != / && ! "$parent" -ef "$dir" ]]; do parent="${parent:h}"; done
  if [[ ${#linked} -gt 0 || "$parent" != / ]]; then
    echo "Refusing to expose the service rules to $label: $rules must be outside the project and have no hard links." >&2
    return 1
  fi
}

# Fingerprint the files that can make host Git run a program. A failure must never look like "no change".
_ai_vault_git_state() {
  "$AI_VAULT_HOME/bin/ai-sandbox" git-fingerprint "$1" || print -r -- "check-failed  \"$2: the Git check did not finish\""
}

# Activity log for vault-ui. It lives in the encrypted vault and never stops a session.
# Sets REPLY to the log of the new session, or to nothing if it is not recorded.
_ai_vault_activity_start() {
  REPLY=""
  [[ "${AI_VAULT_ACTIVITY:-on}" != off ]] || return 0
  if [[ ! -d "$AI_VAULT_VOL" ]]; then
    echo "Activity is not recorded for vault-ui: the vault is locked." >&2
    return 0
  fi
  REPLY=$(python3 -I "$AI_VAULT_HOME/bin/ai_vault_activity.py" start --pid $$ "$@") ||
    { REPLY=""; echo "Activity is not recorded for vault-ui." >&2; }
  return 0
}

# $1 log, $2 action, then its options
_ai_vault_activity() {
  local log="$1" action="$2"
  shift 2
  [[ -z "$log" ]] || python3 -I "$AI_VAULT_HOME/bin/ai_vault_activity.py" "$action" "$log" "$@" || true
}

# $1 folder, $2 state before, $3 state after, $4 activity log
_ai_vault_git_warn() {
  [[ "$2" != "$3" ]] || return 0
  local -a before=("${(@f)2}") after=("${(@f)3}") changed
  changed=("${(@)after:|before}" "${(@)before:|after}")
  changed=("${(@u)changed#*  }")
  print -rl -- $changed | _ai_vault_activity "${4:-}" git
  echo "" >&2
  print -ru2 -- "WARNING: .git/config or .git/hooks changed inside ${(V)1} during this live-mount session!"
  echo "These files can run programs on your Mac. Inspect them before you, your editor or your prompt runs git there:" >&2
  print -rlu2 -- "  "${^changed[1,20]}
  (( ${#changed} <= 20 )) || echo "  ... and $(( ${#changed} - 20 )) more" >&2
}

# Validate explicit VM names (<=23 chars keeps Lima socket path under macOS 104-byte limit)
_ai_vault_is_base() {
  [[ "$1" == vault-base || "$1" == vault-base-macos ]]
}

_ai_vault_validate_name() {
  if _ai_vault_is_base "$1"; then
    echo "Golden template '$1' cannot be used as a project VM." >&2
    return 1
  fi
  local name="$1"
  if [[ ! "$name" =~ '^[a-z0-9][a-z0-9-]{0,22}$' ]]; then
    echo "Invalid VM name '$name'. Use 1-23 lowercase alphanumeric/hyphen chars." >&2
    return 1
  fi
}

# Wait up to 15s for ai-proxy ready JSON file: a Mac that has just booted a VM is slow.
_ai_proxy_wait_ready() {
  local ready_file="$1" pid="$2"
  local i=0
  while (( i < 300 )); do
    [[ -s "$ready_file" ]] && return 0
    kill -0 "$pid" 2>/dev/null || return 1
    sleep 0.05
    (( i++ ))
  done
  return 1
}

# Build provider env assignments pointing at host-side ai-proxy (no raw keys!)
_ai_proxy_build_env_pairs() {
  local base_host="$1"
  local port="$2"
  local cap_token="$3"
  local providers_csv="$4"
  local -a pairs=() opencode=()
  local prov
  for prov in ${(s:,:)providers_csv}; do
    # OpenCode ignores most *_BASE_URL variables, so it also gets the addresses as configuration.
    case "$prov" in
      anthropic|openai|openrouter) opencode+=("$prov $prov/v1") ;;
      gemini) opencode+=("google gemini/v1beta") ;;
      ollama) opencode+=("ollama-cloud ollama/v1") ;;
    esac
    case "$prov" in
      anthropic)
        pairs+=(
          "ANTHROPIC_BASE_URL=http://${base_host}:${port}/anthropic"
          "ANTHROPIC_API_KEY=${cap_token}"
        )
        ;;
      openai)
        pairs+=(
          "OPENAI_BASE_URL=http://${base_host}:${port}/openai/v1"
          "OPENAI_API_KEY=${cap_token}"
        )
        ;;
      gemini)
        pairs+=(
          "GOOGLE_GENERATIVE_AI_BASE_URL=http://${base_host}:${port}/gemini/v1beta"
          "GEMINI_API_KEY=${cap_token}"
        )
        ;;
      openrouter)
        pairs+=(
          "OPENROUTER_BASE_URL=http://${base_host}:${port}/openrouter/v1"
          "OPENROUTER_API_KEY=${cap_token}"
        )
        ;;
      ollama)
        pairs+=(
          "OLLAMA_BASE_URL=http://${base_host}:${port}/ollama/v1"
          "OLLAMA_API_KEY=${cap_token}"
        )
        ;;
      *)  # --github and --service
        pairs+=(
          "AI_VAULT_${${(U)prov}//-/_}_URL=http://${base_host}:${port}/${prov}"
          "AI_VAULT_TOKEN=${cap_token}"
        )
        ;;
    esac
  done
  if (( ${#opencode} )); then
    local entry json=""
    for entry in "${opencode[@]}"; do
      json+=",\"${entry% *}\":{\"options\":{\"baseURL\":\"http://${base_host}:${port}/${entry#* }\"}}"
    done
    pairs+=("OPENCODE_CONFIG_CONTENT={\"provider\":{${json#,}}}")
  fi
  printf '%s\n' "${pairs[@]}"
}

_ai_vault_os() {
  [[ ${1:-} == linux || ${1:-} == macos ]] || { echo "--os requires linux or macos." >&2; return 1; }
}

_ai_vault_project() {
  local name
  name=$("$AI_VAULT_HOME/bin/ai-sandbox" vm-name "${PWD:A}") || return 1
  [[ "$1" != macos ]] || name="m-${name#p-}"
  print -r -- "$name"
}

_ai_vault_workspace() {
  local config="${3:-}" work
  [[ -n $config ]] || config=$(LIMA_HOME="$AI_VAULT_LIMA" limactl list --json "$1") || return 1
  work=$(jq -er --arg os "$2" '.config |
    if $os=="linux" and .os=="Linux" then "/workspace"
    elif $os=="macos" and .os=="Darwin" and .plain==true and (.mounts==null or .mounts==[])
      and (.user.home | test("^/Users/[^/[:cntrl:]]+$") and (endswith("/..")|not) and (endswith("/.")|not))
    then .user.home + "/workspace"
    else error("Guest OS, home or mount configuration mismatch") end' <<<"$config") || return 1
  if [[ $2 == macos && -e "$AI_VAULT_LIMA/$1/.copy-source" ]]; then
    [[ $(cat "$AI_VAULT_LIMA/$1/.copy-workspace") == "$work" ]] || { echo "Guest workspace changed." >&2; return 1; }
  fi
  print -r -- "$work"
}

# Never silently run an existing VM with the old loopback-access default.
_ai_vault_network_ready() {
  local vm="$1" state="$2" config
  config=$(LIMA_HOME="$AI_VAULT_LIMA" limactl list --json "$vm") || return 1
  print -r -- "$config" | jq -e '
    .config.vmType == "vz" and
    ([.config.networks[]? | select(.lima == "user-v2")] | length == 0)
  ' >/dev/null || { echo "hostLoopback protection requires VZ without user-v2 networking." >&2; return 1; }
  if print -r -- "$config" | jq -e '.config.networkOpts.hostLoopback == false' >/dev/null; then
    return 0
  fi
  if [[ "$state" != Stopped ]]; then
    echo "Stop $vm explicitly before enabling hostLoopback protection, then reconnect." >&2
    return 1
  fi
  LIMA_HOME="$AI_VAULT_LIMA" limactl edit "$vm" \
    --set '.networkOpts.hostLoopback=false' --start=false || return 1
  config=$(LIMA_HOME="$AI_VAULT_LIMA" limactl list --json "$vm") || return 1
  print -r -- "$config" | jq -e '.config.networkOpts.hostLoopback == false' >/dev/null
}

# Ensure encrypted sparse bundle is unlocked & mounted
_ai_vault_ensure_unlocked() {
  if [[ ! -d "$AI_VAULT_VOL" ]]; then
    if [[ ! -e "$AI_VAULT_BUNDLE" ]]; then
      echo "Encrypted vault not found at $AI_VAULT_BUNDLE." >&2
      echo "Create it with:" >&2
      echo "  diskutil image create blank --encrypt --format UDSB --size 150g --volumeName AIVault --fs APFS \"$AI_VAULT_BUNDLE\"" >&2
      return 1
    fi
    echo "Unlocking encrypted AI Vault..."
    diskutil image attach "$AI_VAULT_BUNDLE" >/dev/null || return 1
  fi
}

# Defaults always precede optional project-specific rsync exclusion rules.
_ai_vault_transfer_filters() {
  reply=(--exclude-from="$AI_VAULT_HOME/config/copy-excludes")
  [[ ! -L "$1/.vaultignore" ]] || { echo "Refusing symlink .vaultignore." >&2; return 1; }
  if [[ -f "$1/.vaultignore" ]]; then
    python3 -I - "$1/.vaultignore" <<'PYIGNORE' || return 1
from pathlib import Path
import sys
for line in Path(sys.argv[1]).read_text().splitlines():
    line = line.strip()
    if line == '!' or line.startswith(('+ ', '- ')):
        sys.exit('.vaultignore accepts exclusion patterns only; filter-control syntax is forbidden')
PYIGNORE
    reply+=(--filter="merge,- $1/.vaultignore")
  fi
}

# Dry-run only: report excluded entries without copying their contents.
vault-copy-excludes() {
  AI_VAULT_RSYNC="${AI_VAULT_RSYNC:-}" "$AI_VAULT_HOME/bin/ai-sandbox" check-rsync || return 1
  local source_dir="${PWD:A}" empty report
  local -a reply
  _ai_vault_check_safe_dir "$source_dir" "exclusion preview" || return 1
  _ai_vault_transfer_filters "$source_dir" || return 1
  empty=$(mktemp -d) || return 1
  {
    report=$(_ai_vault_rsync -nr --debug=FILTER2 "${reply[@]}" "$source_dir/" "$empty/") || return 1
    if [[ "${1:-}" == --count ]]; then
      print -r -- "$report" | awk '/hiding (file|directory)/ {n++} END {printf "Excluded entries: %d (directories count once). Inspect with vault-copy-excludes.\n", n}'
    else
      print -r -- "$report"
    fi
  } always {
    rmdir "$empty"
  }
}

# Compare contents/modes/links, ignoring timestamp-only bookkeeping changes.
_ai_vault_content_delta() {
  setopt localoptions pipefail
  _ai_vault_rsync -rlpcni --info=nonreg0 --out-format="%i %n%L" "$@" | awk '
    /^cannot delete non-empty directory:/ { next }
    /^\*deleting .*\/$/ { next }
    substr($0,1,1) != "." || substr($0,3,2) != ".." || substr($0,6,6) !~ /^\.*$/ { print }
  '
}

# Compare only transferable content; never consult or execute project Git config.
_ai_vault_check_host_base() {
  local target="$1" baseline="$2" delta
  local -a reply
  [[ -d "$baseline" && ! -L "$baseline" ]] || {
    echo "Missing copy baseline; archive/refresh the workspace before applying." >&2; return 1
  }
  _ai_vault_transfer_filters "$target" || return 1
  delta=$(_ai_vault_content_delta --prune-empty-dirs --delete --safe-links --exclude='.git' --exclude='.[gG][iI][tT]' "${reply[@]}" \
    "$target/" "$baseline/") || return 1
  [[ -z "$delta" ]] || {
    local -a changes=("${(@f)delta}")
    print -ru2 -- "Direction: host -> baseline; deleting means absent on host, new means added on host."
    print -ru2 -- "Host differences (${#changes} entries; first 20):"
    print -rl -- "${changes[@]:0:20}" >&2
    echo "Host content changed since copy/last apply. Keep the stage for manual merge, or archive/refresh the guest." >&2
    return 1
  }
}

# Serialize initial copies on the host; never merge over an existing workspace.
_ai_vault_copy_workspace() {
  AI_VAULT_RSYNC="${AI_VAULT_RSYNC:-}" "$AI_VAULT_HOME/bin/ai-sandbox" check-rsync || return 1
  local vm="$1" source_dir="$2" refresh="${3:-0}" workspace="${4:-/workspace}"
  local state="$AI_VAULT_LIMA/$vm" lock="$AI_VAULT_LIMA/$vm/.copy-lock"
  local marker="$state/.copy-source" baseline_pending="" reply
  mkdir "$lock" 2>/dev/null || {
    echo "Copy initialization is locked at $lock. Retry later; inspect stale locks manually." >&2
    return 1
  }
  {
    if [[ -f "$marker" ]] && (( ! refresh )); then
      [[ "$(cat "$marker")" == "$source_dir" ]] || {
        echo "Workspace belongs to another project; use a different --name." >&2
        return 1
      }
      echo "Reusing $vm:$workspace; host files are not copied again."
      return 0
    fi
    (cd "$source_dir" && vault-copy-excludes --count) || return 1
    baseline_pending=$(mktemp -d "$state/.copy-baseline-XXXXXXXX") || return 1
    local -a reply copy_filters
    _ai_vault_transfer_filters "$source_dir" || return 1
    copy_filters=("${reply[@]}")
    _ai_vault_rsync -rlp --prune-empty-dirs --safe-links --exclude='.git' --exclude='.[gG][iI][tT]' "${copy_filters[@]}" \
      "$source_dir/" "$baseline_pending/" || return 1
    local elevate=""
    [[ "$workspace" != /workspace ]] || elevate=sudo
    if (( refresh )); then
      [[ -t 0 ]] || { echo "--refresh-copy requires interactive confirmation." >&2; return 1; }
      read -r 'reply?Stop agents first. Archive the guest workspace and replace it from the host? Type REPLACE: '
      [[ "$reply" == REPLACE ]] || return 1
      # Keep the entire old workspace, including unpulled files, in the guest.
      LIMA_HOME="$AI_VAULT_LIMA" limactl shell "$vm" bash -lc '
        set -e
        if [ -e "$1" ] || [ -L "$1" ]; then
          backup=$(${2:-} mktemp -d "$1-backup.XXXXXX")
          ${2:-} mv "$1" "$backup/workspace"
          echo "Previous workspace archived at $backup/workspace"
        fi' _ "$workspace" "$elevate" || return 1
      rm -f "$marker" || return 1
    fi
    # Existing unmarked workspaces (legacy or interrupted copy) are never overwritten.
    LIMA_HOME="$AI_VAULT_LIMA" limactl shell "$vm" bash -lc '
      set -e
      if [ -e "$1" ] || [ -L "$1" ]; then
        echo "Existing uninitialized workspace: use --refresh-copy to archive it first." >&2
        exit 1
      fi
      ${2:-} mkdir "$1"
      if [ -n "$2" ]; then "$2" chown "$(id -u):$(id -g)" "$1"; fi' _ "$workspace" "$elevate" || return 1
    _ai_vault_rsync -az --safe-links "${copy_filters[@]}" \
      -e "ssh -F \"$state/ssh.config\"" \
      "$source_dir/" "lima-${vm}:$workspace/" || return 1
    _ai_vault_check_host_base "$source_dir" "$baseline_pending" || return 1
    python3 -I - "$baseline_pending" "$state/.copy-baseline" <<'PYBASE' || return 1
from pathlib import Path
import shutil, sys
source, target = map(Path, sys.argv[1:])
if target.is_symlink():
    sys.exit('Refusing symlink baseline')
if target.exists():
    shutil.rmtree(target)
source.rename(target)
PYBASE
    python3 -I "$AI_VAULT_HOME/bin/ai-vault-stage.py" rotate "$state" || return 1
    if [[ $workspace != /workspace ]]; then print -r -- "$workspace" > "$state/.copy-workspace" || return 1; fi
    print -r -- "$source_dir" > "$marker" || return 1
  } always {
    if [[ -n "$baseline_pending" && -d "$baseline_pending" ]]; then
      python3 -I - "$baseline_pending" <<'PYCLEAN'
import shutil, sys
shutil.rmtree(sys.argv[1])
PYCLEAN
    fi
    rmdir "$lock"
  }
}

# ============================================================
# 1. ENCRYPTED PERSISTENT VAULT VMs (Per-Project Lima + Rosetta)
# ============================================================
# Usage:
#   vault [flags] [cmd...]
#   Flags:
#     --copy          Zero host mounts; rsync $PWD -> /workspace inside VM
#     --shared        Use single shared 'vault' VM instead of per-project VM
#     --name <name>   Explicit VM name (e.g. parallel worker on same project)
#     --rebind        Stop & rebind VM if currently mounted to a different mode/dir
#     --no-proxy      Disable host-side credential proxy for this session
#     --github <owner/repo>  Read-only GitHub access to one repository through the proxy
#     --service <name>       Access to a service from ~/.config/ai-vault/services.json
vault() {
  local -a proxy_args=()
  local copy_mode=0 rebind=0 use_proxy=1 refresh_copy=0
  local mode="$AI_VAULT_MODE"
  local custom_name="" os=linux base=vault-base pull_os=""

  while (( $# > 0 )); do
    case "$1" in
      --os) _ai_vault_os "${2:-}" || return 1; os="$2"; shift 2 ;;
      --copy)     copy_mode=1; shift ;;
      --refresh-copy) copy_mode=1; refresh_copy=1; shift ;;
      --shared)   mode="shared"; shift ;;
      --project)  mode="project"; shift ;;
      --rebind)   rebind=1; shift ;;
      --no-proxy) use_proxy=0; shift ;;
      --name)
        custom_name="${2:-}"
        if [[ -z "$custom_name" ]]; then
          echo "Usage: vault --name <vm-name> [cmd...]" >&2
          return 1
        fi
        shift 2
        ;;
      --github|--service)
        [[ -n "${2:-}" && "$2" != -* ]] || { echo "vault $1 requires a value." >&2; return 1; }
        proxy_args+=("$1" "$2"); shift 2 ;;
      -h|--help)
        cat <<'EOF'
Usage: vault [options] [command...]

Options:
  --os linux|macos Linux by default. Experimental macOS requires an isolated per-project copy.
  --copy           Initialize /workspace once; later entries preserve guest changes
  --refresh-copy   Confirm replacement; archives the entire old guest workspace first
  --name <name>    Use a specific VM instance name (run multiple agents on the same project)
  --shared         Use the single shared 'vault' VM instead of a per-project VM
  --rebind         Switch folders or mount modes. Required to leave a marked copy for a writable host mount
  --no-proxy       Skip host-side credential-injecting reverse proxy
  --github <owner/repo>
                   Read issues, pull requests and CI runs of one GitHub repository
  --service <name> Use a service from ~/.config/ai-vault/services.json (repeatable)
                   With --no-proxy, only --github and --service go through the proxy

Examples:
  vault                    # Per-project VM shell with live $PWD mount
  oc                       # Per-project VM running OpenCode v2
  oc --copy                # Untrusted repo: zero host mounts, copy to /workspace
  vault --name worker-2    # Second parallel VM on the same project
  vault-ls                 # List all Vault VMs
  vault-lock               # Stop all Vault VMs & re-encrypt volume
EOF
        return 0
        ;;
      --) shift; break ;;
      -*)
        echo "Unknown vault option: $1 (try 'vault --help')" >&2
        return 1
        ;;
      *) break ;;
    esac
  done

  if [[ $os == macos ]]; then
    [[ $mode == project && $rebind == 0 ]] || { echo "macOS forbids shared mode and --rebind." >&2; return 1; }
    copy_mode=1
    base=vault-base-macos
    pull_os=" --os macos"
  fi
  local target_dir="${PWD:A}"
  [[ -z "$custom_name" ]] || _ai_vault_validate_name "$custom_name" || return 1
  local access=live
  (( ! copy_mode )) || access=copy
  _ai_vault_check_safe_dir "$target_dir" "AI Vault" "$access" || return 1
  # Get the service keys here, once: a password manager may need the terminal to ask for a password.
  local service_keys='{}'
  if (( ${#proxy_args} )); then
    (( use_proxy )) || proxy_args+=(--no-ai-keys)
    use_proxy=1
    setopt local_options no_xtrace  # `set -x` would print the keys. It is restored when vault returns.
    service_keys="$("$AI_VAULT_HOME/bin/ai-proxy" --print-service-keys "${proxy_args[@]}")" || return 1
  fi
  _ai_vault_ensure_unlocked || return 1

  # Resolve VM instance name
  local vm_name
  if [[ -n "$custom_name" ]]; then
    vm_name="$custom_name"
  elif [[ "$mode" == "shared" ]]; then
    vm_name="vault"
  else
    vm_name=$(_ai_vault_project "$os") || return 1
  fi

  "$AI_VAULT_HOME/bin/ai-sandbox" check-lima || return 1

  # Clone from golden vault-base if instance does not exist yet
  if ! LIMA_HOME="$AI_VAULT_LIMA" limactl list -q 2>/dev/null | grep -qx "$vm_name"; then
    local -a clone_args=(--rosetta --cpus="$AI_VAULT_CPUS" --memory="$AI_VAULT_MEMORY")
    if [[ $os == macos ]]; then
      [[ -f "$AI_VAULT_LIMA/$base/.ready" ]] || { echo "Run vault-init-base --os macos first." >&2; return 1; }
      _ai_vault_workspace "$base" "$os" >/dev/null || return 1
      clone_args=()
    elif ! LIMA_HOME="$AI_VAULT_LIMA" limactl list -q 2>/dev/null | grep -qx "vault-base"; then
      echo "Golden base VM 'vault-base' not found. Initializing it once..."
      "$AI_VAULT_HOME/bin/ai-sandbox" init-base || return 1
    fi
    # Ensure vault-base is stopped before cloning
    local base_status
    base_status=$(LIMA_HOME="$AI_VAULT_LIMA" limactl list -f '{{.Status}}' "$base" 2>/dev/null) || return 1
    if [[ $os == macos && $base_status != Stopped ]]; then echo 'Recheck the macOS base before cloning.' >&2; return 1; fi
    if [[ "$base_status" == "Running" ]]; then
      LIMA_HOME="$AI_VAULT_LIMA" limactl stop vault-base >/dev/null || return 1
    fi
    echo "Cloning per-project VM '$vm_name' from $base..."
    LIMA_HOME="$AI_VAULT_LIMA" limactl clone "$base" "$vm_name" "${clone_args[@]}" \
      --mount-none --start=false >/dev/null || return 1
  fi

  # Check VM status & desired mount configuration
  local vm_status current_mount desired_mount
  vm_status=$(LIMA_HOME="$AI_VAULT_LIMA" limactl list -f '{{.Status}}' "$vm_name" 2>/dev/null)
  if [[ "$vm_status" == Broken ]]; then
    echo "VM '$vm_name' is broken: it no longer answers. Press Repair next to it in the ai-vault app, or run: vault-repair $vm_name" >&2
    return 1
  fi
  local workspace config
  config=$(LIMA_HOME="$AI_VAULT_LIMA" limactl list --json "$vm_name") || return 1
  workspace=$(_ai_vault_workspace "$vm_name" "$os" "$config") || return 1
  current_mount=$(jq -r '.config.mounts[0].location // empty' <<<"$config") || return 1
  _ai_vault_network_ready "$vm_name" "$vm_status" || return 1
  if (( copy_mode )); then
    desired_mount=""
  else
    desired_mount="$target_dir"
  fi

  # Never switch an isolated copy to a writable host mount implicitly.
  if (( ! rebind )) && [[ -z "$current_mount" && -n "$desired_mount" &&
        -e "$AI_VAULT_LIMA/$vm_name/.copy-source" ]]; then
    echo "VM '$vm_name' holds an isolated copy. Use 'vault --copy' to continue, or 'vault --rebind' to mount $target_dir read-write." >&2
    return 1
  fi

  if [[ "$vm_status" == "Running" && "$current_mount" != "$desired_mount" ]]; then
    if (( rebind )) || [[ -z "$current_mount" && -n "$desired_mount" ]]; then
      echo "Rebinding VM '$vm_name'..."
      LIMA_HOME="$AI_VAULT_LIMA" limactl stop "$vm_name" >/dev/null || return 1
      vm_status="Stopped"
    else
      echo "VM '$vm_name' is currently running with mount: ${current_mount:-none (copy mode)}"
      echo "Run 'vault --rebind' to switch it, or use '--name <other>' for a separate VM."
      return 1
    fi
  fi

  if [[ "$vm_status" != "Running" ]]; then
    if (( copy_mode )); then
      LIMA_HOME="$AI_VAULT_LIMA" limactl edit "$vm_name" --mount-none --start=false >/dev/null || return 1
    else
      LIMA_HOME="$AI_VAULT_LIMA" limactl edit "$vm_name" --mount-only "${target_dir}:w" --start=false >/dev/null || return 1
    fi
    echo "Starting VM '$vm_name'..."
    LIMA_HOME="$AI_VAULT_LIMA" limactl start "$vm_name" >/dev/null || return 1
  fi

  # In copy mode, rsync $PWD into /workspace inside the VM (zero host mounts!)
  local workdir="$target_dir"
  local ssh_cfg="$AI_VAULT_LIMA/$vm_name/ssh.config"
  if (( copy_mode )); then
    workdir="$workspace"
    _ai_vault_copy_workspace "$vm_name" "$target_dir" "$refresh_copy" "$workspace" || return 1
  fi

  local REPLY activity=""
  _ai_vault_activity_start --where vault --vm "$vm_name" --os "$os" --mode "$access" --dir "$target_dir" \
    --proxy "$use_proxy" -- "$@"
  activity="$REPLY"

  # Snapshot Git control files before a live-mount session, also when there is no repository yet.
  local git_fp_before=""
  if (( ! copy_mode )); then git_fp_before="$(_ai_vault_git_state "$target_dir" before)"; fi

  # Start host-side credential-injecting reverse proxy + SSH reverse tunnel
  local proxy_pid="" tunnel_pid="" ready_file=""
  local -a guest_env_args=()
  if (( use_proxy )); then
    local cap_token
    cap_token="ai_cap_$(openssl rand -hex 24)"
    # A private folder: nobody else can create the file first and point the session at another port.
    ready_file="$(mktemp -d "${TMPDIR:-/tmp}/ai-proxy.XXXXXX")/ready" || return 1
    # `print` is a builtin, so the keys never appear in process arguments or the environment.
    print -r -- "$service_keys" | AI_PROXY_CAP_TOKEN="$cap_token" "$AI_VAULT_HOME/bin/ai-proxy" --keys-stdin \
      --stop-with-pid $$ --bind 127.0.0.1 --port 0 --ready-file "$ready_file" --activity-file "$activity" "${proxy_args[@]}" >/dev/null 2>&1 &
    proxy_pid=$!
    service_keys=""

    if _ai_proxy_wait_ready "$ready_file" "$proxy_pid"; then
      local proxy_port providers_csv
      proxy_port="$(jq -r '.port' "$ready_file")"
      providers_csv="$(jq -r '.providers | join(",")' "$ready_file")"
      if [[ -n "$providers_csv" ]]; then
        # The first attempt can fail while a freshly booted guest is still settling.
        local attempt
        for attempt in 1 2 3 4 5; do
          ssh -F "$ssh_cfg" \
            -o ControlMaster=no -o ControlPath=none -o ExitOnForwardFailure=yes \
            -N -R "127.0.0.1:${proxy_port}:127.0.0.1:${proxy_port}" "lima-${vm_name}" >/dev/null 2>&1 &
          tunnel_pid=$!
          sleep 0.25
          kill -0 "$tunnel_pid" 2>/dev/null && break
          tunnel_pid=""
          sleep 1
        done
        if [[ -n "$tunnel_pid" ]]; then
          local line
          while IFS= read -r line; do
            [[ -n "$line" ]] && guest_env_args+=("$line")
          done < <(_ai_proxy_build_env_pairs "127.0.0.1" "$proxy_port" "$cap_token" "$providers_csv")
        fi
      else
        kill "$proxy_pid" 2>/dev/null || true
        proxy_pid=""
      fi
    else
      kill "$proxy_pid" 2>/dev/null || true
      proxy_pid=""
    fi
  fi

  # Requested services must not be silently missing from the session.
  if (( ${#proxy_args} && ! ${#guest_env_args} )); then
    if [[ -n "$proxy_pid" ]]; then
      kill "$proxy_pid" 2>/dev/null || true
      echo "The SSH tunnel for --github/--service did not start." >&2
    else
      echo "The proxy for --github/--service did not start." >&2
    fi
    rm -rf "${ready_file:h}"
    _ai_vault_activity "$activity" end --status 1
    return 1
  fi

  # Enter the VM with guaranteed cleanup of proxy, tunnel, iTerm2 profile, and git-hook check
  local prev_profile="${ITERM_PROFILE:-Default}"
  {
    _iterm_set_profile "AI Vault"
    # The background server of OpenCode outlives a session and would keep its old address and token.
    if (( ${#guest_env_args} )) && [[ ${1:-} == opencode && " $* " != *" --standalone "* && " $* " != *" --server"* ]]; then
      case "${2:-}" in
        run|mini) set -- opencode "$2" --standalone "${@:3}" ;;
        ''|-*|.|/*) set -- opencode --standalone "${@:2}" ;;
      esac
    fi
    if [[ $os == macos ]]; then
      if (( $# )); then set -- zsh -lc 'exec "$@"' _ "$@"; else set -- zsh -l; fi
    fi
    if (( ${#guest_env_args[@]} > 0 )); then
      if (( $# == 0 )); then
        LIMA_HOME="$AI_VAULT_LIMA" limactl shell --workdir "$workdir" "$vm_name" \
          env "${guest_env_args[@]}" bash -l
      else
        LIMA_HOME="$AI_VAULT_LIMA" limactl shell --workdir "$workdir" "$vm_name" \
          env "${guest_env_args[@]}" "$@"
      fi
    else
      LIMA_HOME="$AI_VAULT_LIMA" limactl shell --workdir "$workdir" "$vm_name" "$@"
    fi
  } always {
    local session_status=$?
    _iterm_set_profile "$prev_profile"
    [[ -n "$tunnel_pid" ]] && kill "$tunnel_pid" 2>/dev/null || true
    [[ -n "$proxy_pid" ]]  && kill "$proxy_pid" 2>/dev/null || true
    [[ -n "$ready_file" ]] && rm -rf "${ready_file:h}" 2>/dev/null || true

    if (( copy_mode )); then
      echo ""
      echo "Copy-mode session ended ($vm_name:$workspace). Run 'vault-pull${pull_os}' to inspect & pull changes (excluding .git/)."
    else
      _ai_vault_git_warn "$target_dir" "$git_fp_before" "$(_ai_vault_git_state "$target_dir" after)" "$activity"
    fi
    _ai_vault_activity "$activity" end --status "$session_status"
  }
}

# Launch OpenCode v2 inside the project Vault VM (supports vault flags like --copy, --name, --shared)
oc() {
  local -a vflags=()
  while (( $# > 0 )); do
    case "$1" in
      --github|--service)
        [[ -n "${2:-}" && "$2" != -* ]] || { echo "oc $1 requires a value." >&2; return 1; }
        vflags+=("$1" "$2"); shift 2 ;;
      --copy|--refresh-copy|--shared|--project|--rebind|--no-proxy)
        vflags+=("$1"); shift ;;
      --os=*) echo "Use oc --os macos or oc --os linux (with a space)." >&2; return 1 ;;
      --os|--name)
        [[ -n ${2:-} && $2 != -* ]] || { echo "oc $1 requires a value." >&2; return 1; }
        vflags+=("$1" "${2:-}"); shift 2 ;;
      *) break ;;
    esac
  done
  vault "${vflags[@]}" opencode "$@"
}

# Pull changes safely from copy-mode /workspace (excludes .git/ and rejects escaping symlinks)
vault-pull() {
  AI_VAULT_RSYNC="${AI_VAULT_RSYNC:-}" "$AI_VAULT_HOME/bin/ai-sandbox" check-rsync || return 1
  local os=linux apply=0 delete_files=0 mode="$AI_VAULT_MODE" custom_name="" dest_dir=""
  while (( $# > 0 )); do
    case "$1" in
      --os) _ai_vault_os "${2:-}" || return 1; os="$2"; shift 2 ;;
      --apply) apply=1; shift ;;
      --delete) delete_files=1; shift ;;
      --shared) mode="shared"; shift ;;
      --name)
        [[ -n "${2:-}" ]] || { echo "--name requires a VM name." >&2; return 1; }
        custom_name="$2"; shift 2 ;;
      -h|--help)
        echo "Usage: vault-pull [--os linux|macos] [--name <vm>] [--shared] [new-stage-dir]"
        echo "       vault-pull --apply [--delete] <reviewed-stage-dir>"
        return 0 ;;
      -*) echo "Unknown pull option: $1" >&2; return 1 ;;
      *)
        [[ -z "$dest_dir" ]] || { echo "Specify one staging directory." >&2; return 1; }
        dest_dir="$1"; shift ;;
    esac
  done
  [[ -z "$custom_name" ]] || _ai_vault_validate_name "$custom_name" || return 1
  [[ $os != macos || $mode == project ]] || { echo "macOS does not support shared mode." >&2; return 1; }
  (( ! delete_files || apply )) || { echo "--delete requires --apply and a reviewed stage." >&2; return 1; }
  local target_dir="${PWD:A}"
  local -a reply copy_filters
  _ai_vault_transfer_filters "$target_dir" || return 1
  copy_filters=(--no-specials --no-devices --safe-links --exclude='.git'
    --exclude='.[gG][iI][tT]' --exclude='/.vaultignore' "${reply[@]}")
  _ai_vault_check_safe_dir "$target_dir" "vault-pull" || return 1
  if (( apply )); then
    [[ -n "$dest_dir" ]] || { echo "--apply requires the reviewed staging directory." >&2; return 1; }
    local copy_state
    copy_state=$(python3 -I "$AI_VAULT_HOME/bin/ai-vault-stage.py" check "$dest_dir" "$target_dir") || return 1
    local -a delete_args=()
    (( ! delete_files )) || delete_args=(--delete)
    if _ai_vault_check_host_base "$target_dir" "$copy_state/.copy-baseline"; then
      _ai_vault_rsync -ac "${delete_args[@]}" "${copy_filters[@]}" \
        "${dest_dir:A}/files/" "$target_dir/" || return 1
    else
      local pending
      pending=$(_ai_vault_content_delta "${delete_args[@]}" "${copy_filters[@]}" \
        "${dest_dir:A}/files/" "$target_dir/") || return 1
      [[ -z "$pending" ]] || return 1
      echo "Host already contains this reviewed stage; recovering the baseline update."
    fi
    # Advance from the reviewed snapshot, not a possibly concurrently edited host.
    _ai_vault_rsync -rlpc --prune-empty-dirs "${delete_args[@]}" "${copy_filters[@]}" \
      "${dest_dir:A}/files/" "$copy_state/.copy-baseline/" || return 1
    _ai_vault_check_host_base "$target_dir" "$copy_state/.copy-baseline" || {
      echo "Baseline still differs. Retry this stage with the SAME flags as the first apply; generation unchanged." >&2
      return 1
    }
    python3 -I "$AI_VAULT_HOME/bin/ai-vault-stage.py" rotate "$copy_state" || return 1
    echo "Applied the staged copy. Review with git status and git diff."
    echo "Staging retained; remove after review: rm -r -- ${(q)${dest_dir:A}}"
    return 0
  fi
  _ai_vault_ensure_unlocked || return 1
  local vm_name
  if [[ -n "$custom_name" ]]; then
    vm_name="$custom_name"
  elif [[ "$mode" == shared ]]; then
    vm_name=vault
  else
    vm_name=$(_ai_vault_project "$os") || return 1
  fi
  local workspace
  workspace=$(_ai_vault_workspace "$vm_name" "$os") || return 1
  local ssh_cfg="$AI_VAULT_LIMA/$vm_name/ssh.config"
  [[ -f "$ssh_cfg" ]] || { echo "No ssh.config for $vm_name." >&2; return 1; }
  local pull_dir
  if [[ -n "$dest_dir" ]]; then
    pull_dir="${dest_dir:A}"
    if [[ "$pull_dir" == "$target_dir"/* &&
          ( "${pull_dir:h}" != "$target_dir" || "${pull_dir:t}" != .vault-pull-* ) ]]; then
      echo "Inside the project, staging must be a top-level .vault-pull-* directory." >&2
      return 1
    fi
    (umask 077; mkdir "$pull_dir") || return 1
  else
    pull_dir=$(mktemp -d "$target_dir/.vault-pull-XXXXXXXX") || return 1
  fi
  mkdir "$pull_dir/files" || return 1
  _ai_vault_rsync -az "${copy_filters[@]}" \
    -e "ssh -F \"$ssh_cfg\"" \
    "lima-${vm_name}:$workspace/" "$pull_dir/files/" || return 1
  _ai_vault_rsync -anic --delete "${copy_filters[@]}" \
    "$pull_dir/files/" "$target_dir/" > "$pull_dir/preview.txt" || return 1
  _ai_vault_check_host_base "$target_dir" "$AI_VAULT_LIMA/$vm_name/.copy-baseline" || {
    echo "Unsealed snapshot retained for manual merge: $pull_dir/files. No receipt created; automatic apply refused." >&2
    return 1
  }
  python3 -I "$AI_VAULT_HOME/bin/ai-vault-stage.py" seal "$pull_dir" "$target_dir" "$AI_VAULT_LIMA/$vm_name" || return 1
  local REPLY
  _ai_vault_activity_start --where pull --vm "$vm_name" --os "$os" --mode copy --dir "$target_dir" -- vault-pull
  _ai_vault_activity "$REPLY" end --itemized < "$pull_dir/preview.txt"
  echo "=== Changes in this staged copy ==="
  cat "$pull_dir/preview.txt"
  echo "Deletion lines above are preview only. Plain --apply keeps host-only files; add --delete explicitly to remove them."
  echo "Staged at: $pull_dir"
  echo "Review files, then run: vault-pull --apply ${(q)pull_dir}"
}

# List all VMs inside the encrypted Vault
vault-ls() {
  "$AI_VAULT_HOME/bin/ai-sandbox" ls
}

# Open the dashboard: which agent did what, and when
vault-ui() {
  "$AI_VAULT_HOME/bin/ai-sandbox" ui "$@"
}

# Stop a project VM, named VM, or --all
vault-stop() {
  local os=""
  if [[ ${1:-} == --os ]]; then _ai_vault_os "${2:-}" || return 1; os=$2; shift 2; fi
  [[ $os != macos || $AI_VAULT_MODE == project ]] || { echo "macOS does not support shared mode." >&2; return 1; }
  if (( $# > 1 )) || [[ ${1:-} == -* && ( $1 != --all || -n $os ) ]]; then
    echo "Usage: vault-stop [--os linux|macos] [vm] or vault-stop --all" >&2
    return 1
  fi
  if [[ ! -d "$AI_VAULT_VOL" ]]; then
    echo "AI Vault is locked."
    return 0
  fi
  if [[ "${1:-}" == "--all" ]]; then
    local name names st
    local failed=0
    names=$(LIMA_HOME="$AI_VAULT_LIMA" limactl list -q) || return 1
    for name in ${(f)names}; do
      if ! st=$(LIMA_HOME="$AI_VAULT_LIMA" limactl list -f '{{.Status}}' "$name"); then
        echo "Cannot determine state of $name." >&2
        failed=1
        continue
      fi
      if [[ "$st" == Running ]]; then
        echo "Stopping $name..."
        LIMA_HOME="$AI_VAULT_LIMA" limactl stop "$name" || failed=1
      fi
      if ! st=$(LIMA_HOME="$AI_VAULT_LIMA" limactl list -f '{{.Status}}' "$name"); then
        echo "Cannot verify final state of $name." >&2
        failed=1
      elif [[ "$st" != Stopped ]]; then
        echo "VM $name has status '$st'; expected Stopped." >&2
        [[ "$st" != Broken ]] || echo "Run: vault-repair $name" >&2
        failed=1
      fi
    done
    return "$failed"
  fi

  local vm_name="${1:-}"
  if [[ -z "$vm_name" ]]; then
    if [[ "$AI_VAULT_MODE" == "shared" ]]; then
      vm_name="vault"
    else
      vm_name=$(_ai_vault_project "${os:-linux}") || return 1
    fi
  fi
  [[ -z $os ]] || _ai_vault_workspace "$vm_name" "$os" >/dev/null || return 1
  LIMA_HOME="$AI_VAULT_LIMA" limactl stop "$vm_name"
}

# Remove a project VM (both golden templates require --force)
vault-rm() {
  local force=0 vm_name="" os=""
  while (( $# > 0 )); do
    case "$1" in
      --os) _ai_vault_os "${2:-}" || return 1; os="$2"; shift 2 ;;
      --force|-f) force=1; shift ;;
      *)
        [[ $1 != -* && -z $vm_name ]] || { echo "Usage: vault-rm [--os linux|macos] [--force] [vm]" >&2; return 1; }
        vm_name="$1"; shift ;;
    esac
  done
  if [[ -z "$vm_name" ]]; then
    vm_name=$(_ai_vault_project "${os:-linux}") || return 1
  fi
  [[ $os != macos || $AI_VAULT_MODE == project ]] || { echo "macOS does not support shared mode." >&2; return 1; }
  if (( ! force )) && _ai_vault_is_base "$vm_name"; then
    echo "Refusing to delete golden template '$vm_name' without --force." >&2
    return 1
  fi
  _ai_vault_ensure_unlocked || return 1
  [[ -z $os ]] || _ai_vault_workspace "$vm_name" "$os" >/dev/null || return 1
  LIMA_HOME="$AI_VAULT_LIMA" limactl stop "$vm_name" 2>/dev/null || true
  LIMA_HOME="$AI_VAULT_LIMA" limactl delete "$vm_name"
}

# Stop ALL running Vault VMs and immediately re-lock/encrypt the volume
# Lima calls a VM Broken when its host process is gone or no longer answers, for example after
# the vault volume was ejected by force. A normal stop cannot reach it. Its disk is kept.
vault-repair() {
  local name="${1:-}" names st
  if (( $# != 1 )) || [[ -z $name || $name == -* ]]; then
    echo "Usage: vault-repair <vm>" >&2
    return 1
  fi
  [[ -d "$AI_VAULT_VOL" ]] || { echo "AI Vault is locked." >&2; return 1; }
  names=$(LIMA_HOME="$AI_VAULT_LIMA" limactl list -q) || return 1
  (( ${${(f)names}[(Ie)$name]} )) || { echo "VM $name does not exist." >&2; return 1; }
  st=$(LIMA_HOME="$AI_VAULT_LIMA" limactl list -f '{{.Status}}' "$name") || return 1
  [[ "$st" == Broken ]] || { echo "VM $name is $st, not Broken. Nothing was changed." >&2; return 1; }
  LIMA_HOME="$AI_VAULT_LIMA" limactl stop --force "$name" || return 1
  st=$(LIMA_HOME="$AI_VAULT_LIMA" limactl list -f '{{.Status}}' "$name") || return 1
  [[ "$st" == Stopped ]] || { echo "VM $name still has status '$st'." >&2; return 1; }
  echo "VM $name is stopped. It starts again with the next session."
}

vault-lock() {
  if [[ -d "$AI_VAULT_VOL" ]]; then
    vault-stop --all || return 1
    diskutil eject "$AI_VAULT_VOL" && echo "AI Vault locked & encrypted."
  else
    echo "AI Vault is already locked."
  fi
}

# Single-session convenience: unlock -> run -> lock when no other VMs remain
vault-once() {
  vault "$@"
  vault-lock
}

# Initialize golden vault-base VM or upgrade OpenCode v2 across base + ai-ephemeral
vault-init-base() { "$AI_VAULT_HOME/bin/ai-sandbox" init-base "$@"; }
vault-upgrade()   { "$AI_VAULT_HOME/bin/ai-sandbox" upgrade "$@"; }
ai-keys()         { "$AI_VAULT_HOME/bin/ai-sandbox" keys "$@"; }

# ============================================================
# 2. EPHEMERAL AI RESEARCH MICROVM (Apple container, auto-deleted)
# ============================================================
# Usage:
#   ai-tmp              -> pure research (ZERO Mac files), deleted on exit
#   ai-tmp .            -> live-mounts ONLY $PWD at /workspace, deleted on exit
#   ai-tmp --copy       -> copies $PWD without excluded files (secrets, .git/hooks), diff on exit
#   ai-tmp shell        -> drops into bash instead of opencode
#   ai-tmp . shell      -> live-mounts $PWD and drops into bash
#   ai-tmp --no-proxy   -> skip host-side credential proxy
ai-tmp() {
  local live_mount=0 copy_mode=0 apply_copy=0 use_proxy=1
  local -a mount_args=() copy_filters=()
  local -a cmd=("opencode")

  while (( $# > 0 )); do
    case "$1" in
      .)          live_mount=1; shift ;;
      --copy)     copy_mode=1; shift ;;
      --apply)    apply_copy=1; shift ;;
      --no-proxy) use_proxy=0; shift ;;
      shell)      cmd=("bash"); shift; break ;;
      -h|--help)
        cat <<'EOF'
Usage: ai-tmp [.|--copy] [--apply] [--no-proxy] [shell] [args...]

  ai-tmp              Pure research microVM (zero host files, OpenCode v2)
  ai-tmp .            Live-mount ONLY $PWD at /workspace
  ai-tmp --copy       Copy $PWD to a temp dir without the files in vault-copy-excludes, diff on exit
  ai-tmp shell        Drop into bash instead of OpenCode
EOF
        return 0
        ;;
      *) break ;;
    esac
  done

  local target_dir="${PWD:A}"
  local stage_dir="" git_fp_before=""

  if (( live_mount && copy_mode )); then
    echo "Choose either '.' (live mount) or '--copy' (isolated copy), not both." >&2
    return 1
  fi

  if (( live_mount )); then
    _ai_vault_check_safe_dir "$target_dir" "ai-tmp" live || return 1
    mount_args=(-v "$target_dir:/workspace" -w /workspace)
    git_fp_before="$(_ai_vault_git_state "$target_dir" before)"
  elif (( copy_mode )); then
    _ai_vault_check_safe_dir "$target_dir" "ai-tmp" || return 1
    AI_VAULT_RSYNC="${AI_VAULT_RSYNC:-}" "$AI_VAULT_HOME/bin/ai-sandbox" check-rsync || return 1
    local -a reply
    _ai_vault_transfer_filters "$target_dir" || return 1
    copy_filters=("${reply[@]}")
    stage_dir="$(mktemp -d "${TMPDIR:-/tmp}/ai-tmp-copy.XXXXXX")" || return 1
    _ai_vault_rsync -a "${copy_filters[@]}" "$target_dir/" "$stage_dir/" || { rm -rf "$stage_dir"; return 1; }
    mount_args=(-v "$stage_dir:/workspace" -w /workspace)
  fi

  local REPLY activity="" access=none
  (( ! live_mount )) || access=live
  (( ! copy_mode )) || access=copy
  _ai_vault_activity_start --where tmp --mode "$access" --dir "$target_dir" --proxy "$use_proxy" -- "${cmd[@]}" "$@"
  activity="$REPLY"

  # Start host-side credential-injecting reverse proxy (CIDR-restricted to container vmnet subnet)
  local proxy_pid="" ready_file=""
  local -a env_args=()
  if (( use_proxy )); then
    local bridge_ip bridge_subnet cap_token
    read -r bridge_ip bridge_subnet < <("$AI_VAULT_HOME/bin/ai-sandbox" container-net)
    cap_token="ai_cap_$(openssl rand -hex 24)"
    ready_file="$(mktemp -d "${TMPDIR:-/tmp}/ai-proxy-tmp.XXXXXX")/ready" || return 1

    AI_PROXY_CAP_TOKEN="$cap_token" "$AI_VAULT_HOME/bin/ai-proxy" \
      --stop-with-pid $$ --bind "$bridge_ip" --port 0 \
      --allow-cidr "$bridge_subnet" --fallback-bind-any \
      --ready-file "$ready_file" --activity-file "$activity" >/dev/null 2>&1 &
    proxy_pid=$!

    if _ai_proxy_wait_ready "$ready_file" "$proxy_pid"; then
      local proxy_port providers_csv line
      proxy_port="$(jq -r '.port' "$ready_file")"
      providers_csv="$(jq -r '.providers | join(",")' "$ready_file")"
      if [[ -n "$providers_csv" ]]; then
        while IFS= read -r line; do
          [[ -n "$line" ]] && env_args+=(-e "$line")
        done < <(_ai_proxy_build_env_pairs "$bridge_ip" "$proxy_port" "$cap_token" "$providers_csv")
      else
        kill "$proxy_pid" 2>/dev/null || true
        proxy_pid=""
      fi
    else
      kill "$proxy_pid" 2>/dev/null || true
      proxy_pid=""
    fi
  fi

  local -a tty_args=(-i)
  [[ -t 0 && -t 1 ]] && tty_args=(-it)

  local run_status=0 prev_profile="${ITERM_PROFILE:-Default}"
  {
    _iterm_set_profile "AI Ephemeral"
    # no-aaaa: the container network has no IPv6 route, and its DNS relay fails on long IPv6 answers.
    container run --rm "${tty_args[@]}" --cpus "$AI_TMP_CPUS" --memory "$AI_TMP_MEMORY" --dns-option no-aaaa \
      "${mount_args[@]}" "${env_args[@]}" \
      ai-ephemeral "${cmd[@]}" "$@" || run_status=$?
  } always {
    _iterm_set_profile "$prev_profile"
    [[ -n "$proxy_pid" ]]  && kill "$proxy_pid" 2>/dev/null || true
    [[ -n "$ready_file" ]] && rm -rf "${ready_file:h}" 2>/dev/null || true

    if (( live_mount )); then
      _ai_vault_git_warn "$target_dir" "$git_fp_before" "$(_ai_vault_git_state "$target_dir" after)" "$activity"
    fi

    local delta="" extra=""
    if [[ -n "$stage_dir" && -d "$stage_dir" ]]; then
      # Names and links in the copy come from the guest. rsync escapes control characters and does not
      # follow links; `diff` does neither, so a file name could send commands to the terminal.
      local -a git_filters=(--safe-links --no-specials --no-devices --exclude='.git' --exclude='.[gG][iI][tT]')
      local -a return_args=(-ac "${git_filters[@]}" --exclude='/.vaultignore' "${copy_filters[@]}" "$stage_dir/" "$target_dir/")
      if ! delta="$(_ai_vault_content_delta --delete "${return_args[@]:1}")" ||
         ! extra="$(_ai_vault_content_delta "${git_filters[@]}" "$stage_dir/" "$target_dir/")"; then
        (( run_status )) || run_status=1
        print -ru2 -- "Could not compare the copy with $target_dir. The edited copy is kept at: $stage_dir"
      elif [[ -z "$delta$extra" ]]; then
        rm -rf "$stage_dir"
      elif (( apply_copy )); then
        if _ai_vault_rsync "${return_args[@]}" &&
           extra="$(_ai_vault_content_delta "${git_filters[@]}" "$stage_dir/" "$target_dir/")"; then
          echo "Applied non-.git changes from ephemeral copy into $target_dir."
          if [[ -z "$extra" ]]; then
            rm -rf "$stage_dir"
          else
            echo "Files on the exclusion list were not applied:"
            print -r -- "$extra"
            echo "Staged copy kept at: $stage_dir"
          fi
        else
          (( run_status )) || run_status=1
          print -ru2 -- "Apply failed. The edited copy is kept at: $stage_dir"
        fi
      else
        echo ""
        echo "=== Ephemeral copy diff (host vs isolated copy) ==="
        [[ -z "$delta" ]] || print -r -- "$delta"
        [[ "$delta" != *'*deleting'* ]] || echo "Deletion lines are for information only: applying keeps host files."
        [[ -n "$delta" ]] || { echo "Only files on the exclusion list changed. They are never applied:"; print -r -- "$extra"; }
        echo ""
        echo "Staged copy kept at: $stage_dir"
        print -r -- "To apply non-.git changes: ${(q)AI_VAULT_RSYNC} ${(q)return_args[@]}"
      fi
    fi
    print -r -- "$delta"$'\n'"$extra" | _ai_vault_activity "$activity" end --status "$run_status" --itemized
  }
  return "$run_status"
}
