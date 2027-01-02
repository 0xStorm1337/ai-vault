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

# For output that is shown or kept: file names can come from the guest and must not control the terminal.
_ai_vault_rsync_report() {
  # Without multios off, zsh would send standard output to the inner pipe as well.
  setopt localoptions pipefail nomultios
  local -a escape=(python3 -I "$AI_VAULT_HOME/bin/ai-vault-stage.py" escape)
  { _ai_vault_rsync "$@" 2>&1 >&3 3>&- | "${escape[@]}" >&2 3>&- } 3>&1 | "${escape[@]}"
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

# These functions run in your interactive shell. "emulate -L zsh" keeps its options (such as ksh_arrays or
# nobareglobqual) from changing what the guardrail checks.

# Sets REPLY to the real path of $1. macOS shows its data volume twice: /System/Volumes/Data/Users is /Users.
_ai_vault_real_path() {
  emulate -L zsh
  REPLY="${1:A}"
  if [[ "${REPLY:l}" == /system/volumes/data || "${REPLY:l}" == /system/volumes/data/* ]]; then
    REPLY="${REPLY[21,-1]:-/}"
  fi
}

# True if $2 is $1 or lies below it. -ef matches existing paths across symlinks and letter case;
# lexical comparison also catches targets that do not exist yet (such as an unmounted vault).
_ai_vault_contains() {
  emulate -L zsh
  [[ -n "${1:-}" && -n "${2:-}" ]] || return 1
  local REPLY outer inner
  _ai_vault_real_path "$1"; outer="$REPLY"
  _ai_vault_real_path "$2"; inner="$REPLY"
  local outer_low="${outer:l}" inner_low="${inner:l}"
  [[ "$outer" == "/" ]] && return 0
  if [[ "$inner" == "$outer" || "$inner" == "$outer"/* ||
        "$inner_low" == "$outer_low" || "$inner_low" == "$outer_low"/* ]]; then
    return 0
  fi
  [[ -e "$1" ]] || return 1
  until [[ "$inner" -ef "$1" ]]; do
    [[ "$inner" != / ]] || return 1
    inner="${inner:h}"
  done
}

# Follow $1 like the kernel does. Sets REPLY to the file it opens and reply to the real folder of every
# symbolic link on the way, and of every folder left with "..", which could be replaced by a link: whoever
# can write to one of these folders decides which file is opened.
_ai_vault_follow() {
  emulate -L zsh
  local at="" part
  local -a todo=("${(@s:/:)1}")
  local -i links=0
  [[ "$1" == /* ]] || todo=("${(@s:/:)PWD}" "$todo[@]")
  reply=()
  while (( ${#todo} )); do
    part="${todo[1]}"
    shift todo
    case "$part" in
      ''|.) continue ;;
      ..) at="${at%/*}"; reply+=("${at:-/}"); continue ;;
    esac
    if [[ -L "$at/$part" ]]; then
      (( links += 1 ))
      (( links <= 40 )) || return 1
      reply+=("${at:-/}")
      part=$(readlink "$at/$part") || return 1
      todo=("${(@s:/:)part}" "$todo[@]")
      [[ "$part" != /* ]] || at=""
    else
      at="$at/$part"
    fi
  done
  REPLY="${at:-/}"
}

# Host isolation guardrail: refuse /, ~ and everything above it, credential folders and the vault itself.
# The third argument "live" adds the rules for a writable mount.
_ai_vault_check_safe_dir() {
  emulate -L zsh
  local dir="$1" private cloud library=0 unsafe=0
  local label="${2:-AI sandbox}"
  if _ai_vault_contains "$HOME/Library" "$dir"; then
    library=1
    # iCloud Drive, Dropbox, Google Drive and OneDrive keep ordinary projects below these two folders.
    for cloud in "$HOME/Library/Mobile Documents" "$HOME/Library/CloudStorage"; do
      if _ai_vault_contains "$cloud" "$dir" && ! _ai_vault_contains "$dir" "$cloud"; then library=0; fi
    done
  fi
  if (( library )) || [[ "$dir" == "/" ]] || _ai_vault_contains "$dir" "$HOME" ||
     _ai_vault_contains /System "$dir" ||
     _ai_vault_contains "$dir" "$AI_VAULT_VOL" || _ai_vault_contains "$AI_VAULT_VOL" "$dir" ||
     _ai_vault_contains "$dir" "$AI_VAULT_LIMA" || _ai_vault_contains "$AI_VAULT_LIMA" "$dir" ||
     _ai_vault_contains "$dir" "$AI_VAULT_BUNDLE" || _ai_vault_contains "$AI_VAULT_BUNDLE" "$dir"; then
    unsafe=1
  fi
  for private in .ssh .aws .azure .gnupg .kube .docker .config/gcloud .config/gh .config/op Library/Keychains; do
    if _ai_vault_contains "$HOME/$private" "$dir" || _ai_vault_contains "$dir" "$HOME/$private"; then unsafe=1; fi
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
  # A guest must never be able to create, edit or replace the service rules or the settings, which hold the
  # protection switches, not even in a session that does not use them. So a symbolic link that leads to them
  # counts too, and (Nl+1) finds hard links.
  local file REPLY="" folder exposed
  local -a reply=() linked=()
  for file in "${AI_VAULT_SERVICES:-$HOME/.config/ai-vault/services.json}" "${AI_VAULT_SETTINGS:-$HOME/.config/ai-vault/settings.json}"; do
    exposed=0
    _ai_vault_follow "$file" || exposed=1
    linked=("$REPLY"(Nl+1))
    if [[ ${#linked} -gt 0 ]] || _ai_vault_contains "$dir" "$REPLY" || _ai_vault_contains "$REPLY" "$dir"; then exposed=1; fi
    for folder in "$reply[@]"; do
      if _ai_vault_contains "$dir" "$folder"; then exposed=1; fi
    done
    if (( exposed )); then
      print -ru2 -- "Refusing to expose the service rules or settings to $label: ${(V)file} and every link to it must be outside the project and have no hard links."
      return 1
    fi
  done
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
  setopt localoptions extendedglob
  local -a before=() after=() changed=() major=() minor=()
  local entry plain minor_name='*[/"](.gitattributes"|.husky/*)' git_name='*[/"].git[. ]#[/"]*'
  [[ -z "$2" ]] || before=("${(@f)2}")
  [[ -z "$3" ]] || after=("${(@f)3}")
  changed=("${(@)after:|before}" "${(@)before:|after}")
  changed=("${(@u)changed#*  }")
  # Only 20 names are shown: attributes and husky files must not push out changes to a .git.
  # Names are JSON: \uXXXX is an invisible character in a .git lookalike.
  for entry in "${(@)changed}"; do
    plain="${${(L)entry}//\\u[0-9a-f](#c4)/}"
    if [[ "$plain" == ${~minor_name} && "$plain" != ${~git_name} ]]; then
      minor+=("$entry")
    else
      major+=("$entry")
    fi
  done
  changed=("${(@)major}" "${(@)minor}")
  print -rl -- $changed | _ai_vault_activity "${4:-}" git
  echo "" >&2
  print -ru2 -- "WARNING: .git/config or .git/hooks changed inside ${(V)1} during this live-mount session!"
  echo "These files can run programs on your Mac. Inspect them before you, your editor or your prompt runs git there:" >&2
  print -rlu2 -- "  "${^changed[1,20]}
  (( ${#changed} <= 20 )) || echo "  ... and $(( ${#changed} - 20 )) more" >&2
}

# ---- Protection switches (the Protection page of vault-ui) ----

# Sets REPLY to 1 or 0. A damaged file is an error, never "off".
_ai_vault_protection() {
  local file="${AI_VAULT_SETTINGS:-$HOME/.config/ai-vault/settings.json}" value
  REPLY=0
  [[ -e "$file" || -L "$file" ]] || return 0
  value=$(jq -r --arg name "$1" 'if type != "object" then error("no object") else .[$name] end |
    if . == null or . == false then 0 elif . == true then 1 else error("no switch") end' "$file" 2>/dev/null)
  if [[ "$value" != [01] ]]; then
    print -ru2 -- "Cannot read the protection switches in $file. Set them again on the Protection page of vault-ui."
    return 1
  fi
  REPLY="$value"
}

# Lima's default network is a program on the Mac: every connection of the guest is opened by the Lima
# host process. In this sandbox, that process can only open connections to one port: its own SSH forward
# into the guest. "localhost" means every address of the Mac here, also the one in the local
# network. With all ports open, the guest could reach SSH or file sharing of the Mac.
# Name lookups are closed too, because they can carry data out. The guest cannot change any of this, and it
# needs no administrator rights.
_ai_vault_offline_profile='(version 1)
(allow default)
(deny network-outbound)
(allow network-outbound (remote ip "localhost:PORT"))
(allow network-outbound (remote unix-socket))
(deny network-outbound (literal "/private/var/run/mDNSResponder"))
(deny mach-lookup (global-name "com.apple.dnssd.service"))'
# $1 port, then the command
_ai_vault_offline_run() { /usr/bin/sandbox-exec -p "${_ai_vault_offline_profile/PORT/$1}" "${@:2}"; }

# Identifies the running Lima host process, so that a record of an earlier start never counts.
_ai_vault_host_process() {
  local pid
  pid=$(<"$AI_VAULT_LIMA/$1/ha.pid") 2>/dev/null || return 1
  [[ "$pid" == <-> ]] || return 1
  print -r -- "$pid $(TZ=UTC0 LC_ALL=C /bin/ps -o lstart= -p "$pid")"  # vault-ui compares the same text
}

_ai_vault_is_offline() {
  local record="$AI_VAULT_LIMA/$1/ai-vault-offline" now
  [[ -f "$record" ]] && now=$(_ai_vault_host_process "$1") && [[ "$(<"$record")" == "$now" ]]
}

# $1 VM, $2 whether to seal its network, $3 the VM configuration
_ai_vault_start_vm() {
  local vm="$1" record="$AI_VAULT_LIMA/$1/ai-vault-offline" now port
  if (( ! $2 )); then
    # If an earlier sealed start has set the port, let Lima choose it again.
    if jq -e '(.config.ssh.localPort // 0) != 0' <<<"$3" >/dev/null; then
      LIMA_HOME="$AI_VAULT_LIMA" limactl edit "$vm" --set '.ssh.localPort=0' --start=false >/dev/null || return 1
    fi
    LIMA_HOME="$AI_VAULT_LIMA" limactl start "$vm" >/dev/null
    return
  fi
  # Any other network does not go through the Lima host process.
  if ! jq -e '(.config.networks // []) == []' <<<"$3" >/dev/null; then
    echo "Network isolation needs Lima's default network, but $vm has another one. Remove 'networks' from its configuration." >&2
    return 1
  fi
  # The sandbox needs the port before the start, so choose a free one here, each time.
  port=$(python3 -I -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])') || return 1
  LIMA_HOME="$AI_VAULT_LIMA" limactl edit "$vm" --set ".ssh.localPort=$port" --start=false >/dev/null || return 1
  LIMA_HOME="$AI_VAULT_LIMA" _ai_vault_offline_run "$port" limactl start "$vm" >/dev/null || return 1
  now=$(_ai_vault_host_process "$vm") && print -r -- "$now" > "$record" && return 0
  echo "Could not confirm network isolation of $vm. It is stopped again." >&2
  LIMA_HOME="$AI_VAULT_LIMA" limactl stop "$vm" >/dev/null 2>&1 || true
  return 1
}

# A host-only network for ai-tmp. Containers on it reach the Mac, where the proxy listens, and nothing else.
_ai_vault_tmp_network=ai-vault-isolated
_ai_vault_tmp_network_ready() {
  local info
  container system status >/dev/null 2>&1 || {
    echo "Apple's container service is not running. Start it with: container system start" >&2
    return 1
  }
  if ! info=$(container network inspect "$_ai_vault_tmp_network" 2>/dev/null) || [[ "$(jq length <<<"$info" 2>/dev/null)" != 1 ]]; then
    container network create --internal "$_ai_vault_tmp_network" >/dev/null || {
      echo "Network isolation of ai-tmp needs macOS 26 and an Apple container version with 'network create --internal'." >&2
      return 1
    }
    info=$(container network inspect "$_ai_vault_tmp_network") || return 1
  fi
  jq -e '[.. | objects | .mode? | strings] | length > 0 and all(. == "hostOnly")' <<<"$info" >/dev/null || {
    echo "The container network $_ai_vault_tmp_network is not host-only. Delete it: container network delete $_ai_vault_tmp_network" >&2
    return 1
  }
}

# Watch the project while a session runs. $1 folder, $2 state before the session, $3 private folder,
# then the command that stops the session. Sets REPLY to the process.
_ai_vault_guard_start() {
  local dir="$1" before="$2" work="$3"
  shift 3
  print -r -- "$before" | python3 -I "$AI_VAULT_HOME/bin/ai-vault-live-guard.py" "$dir" \
    --stop-with-pid $$ --ready-file "$work/ready" -- "$@" >/dev/null 2>"$work/report" &
  REPLY=$!
  _ai_proxy_wait_ready "$work/ready" "$REPLY" && return 0
  kill "$REPLY" 2>/dev/null || true
  cat "$work/report" >&2 || true
  return 1
}

# The way out of an isolated guest. It opens and closes with the switch, during the session too.
# $1 private folder, $2 address to listen on, $3 address of ai-proxy or nothing, then more options.
# Sets reply to the process, the port and the variables that programs in the guest use to find it.
_ai_vault_gate_start() {
  emulate -L zsh
  local work="$1" address="$2" ai_proxy="$3" token port url name
  shift 3
  token="$(openssl rand -hex 24)"
  AI_VAULT_GATE_TOKEN="$token" python3 -I "$AI_VAULT_HOME/bin/ai-vault-gate.py" --bind "$address" --ai-proxy "$ai_proxy" \
    --stop-with-pid $$ --ready-file "$work/gate" "$@" >/dev/null 2>&1 &
  reply=($!)
  if ! _ai_proxy_wait_ready "$work/gate" "$reply[1]" || ! port="$(jq -er .port "$work/gate")"; then
    kill "$reply[1]" 2>/dev/null || true
    reply=()
    echo "The web gate did not start: this session has no web access, also after network isolation is turned off." >&2
    return 1
  fi
  url="http://vault:$token@$address:$port"
  reply+=("$port" NODE_USE_ENV_PROXY=1)
  for name in HTTP_PROXY HTTPS_PROXY http_proxy https_proxy; do reply+=("$name=$url"); done
  for name in NO_PROXY no_proxy; do reply+=("$name=localhost,127.0.0.1,::1,$address"); done
}

# $1 VM, $2 private folder of its guard. A normal stop waits minutes for an answer if the guard force-stops the VM
# at the same time, so it ends when the guard takes over. A subshell, so that your shell shows no job messages.
_ai_vault_stop_with_guard() (
  LIMA_HOME="$AI_VAULT_LIMA" limactl stop "$1" >/dev/null 2>&1 &
  while kill -0 $! 2>/dev/null; do
    if [[ -s "$2/report" ]]; then
      kill $! 2>/dev/null || true
      exit 0
    fi
    sleep 0.2
  done
  wait $!
)

# $1 process, $2 private folder. Says what happened if the guard ended the session or stopped working.
_ai_vault_guard_end() {
  if [[ ! -s "$2/report" ]]; then
    if kill "$1" 2>/dev/null; then
      wait "$1" 2>/dev/null || true  # it ends with a signal or code 3
    else
      echo "WARNING: the live-mount guard stopped working during this session." >&2
    fi
  fi
  if [[ -s "$2/report" ]]; then
    wait "$1" 2>/dev/null || true  # it ends with a signal or code 3
    echo "" >&2
    echo "LIVE-MOUNT GUARD" >&2
    cat "$2/report" >&2
  fi
  rm -rf "$2"
}

# Each session has a file with its state, named after its shell. vault-ui reads them too:
#   starting-<isolation>-<guard>  the VM starts with these switches, and no command has run yet
#   open, guard                   a session without or with a live-mount guard, which follows its switch
#   ... gate                      the session also has a web gate, which follows its switch
_ai_vault_session_state() {
  local folder="$AI_VAULT_LIMA/$1/ai-vault-sessions"
  if [[ -z "$2" ]]; then rm -f "$folder/$$"; return 0; fi
  [[ ! -d "${folder:h}" ]] || { mkdir -p "$folder" && print -r -- "$2" > "$folder/$$"; }
}

# Sessions that use a VM right now, so that the last one can stop it.
_ai_vault_other_sessions() {
  emulate -L zsh
  local file
  for file in "$AI_VAULT_LIMA/$1/ai-vault-sessions"/<->(N); do
    [[ "${file:t}" != "$$" ]] || continue
    if kill -0 "${file:t}" 2>/dev/null; then
      [[ "$(<"$file")" == starting-* ]] || return 0
      continue
    fi
    rm -f "$file"
  done
  return 1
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

# Quote an ssh config path for rsync -e (which parses single and double quotes, not shell escapes).
_ai_vault_rsync_rsh() {
  local sq="'"
  print -r -- "ssh -F '${1//${sq}/'\"'\"'}'"
}

# Defaults always precede optional project-specific rsync exclusion rules.
_ai_vault_transfer_filters() {
  reply=(--exclude-from="$AI_VAULT_HOME/config/copy-excludes")
  [[ ! -L "$1/.vaultignore" ]] || { echo "Refusing symlink .vaultignore." >&2; return 1; }
  if [[ -f "$1/.vaultignore" ]]; then
    local folded pattern
    folded=$(python3 -I "$AI_VAULT_HOME/bin/ai-vault-stage.py" ignore-patterns "$1/.vaultignore") || return 1
    # The file as written, plus versions that match in any letter case like the default rules.
    reply+=(--filter="merge,- $1/.vaultignore")
    for pattern in "${(@0)${folded%$'\0'}}"; do
      [[ -z "$pattern" ]] || reply+=(--filter="- $pattern")
    done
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
    report=$(_ai_vault_rsync_report -nr --debug=FILTER2 "${reply[@]}" "$source_dir/" "$empty/") || return 1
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
  _ai_vault_rsync_report -rlpcni --info=nonreg0 --out-format="%i %n%L" "$@" | awk '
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
      -e "$(_ai_vault_rsync_rsh "$state/ssh.config")" \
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

typeset -g _AI_VAULT_LAST_VM=""  # the VM that the last vault call used; empty when it stopped before that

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
  _AI_VAULT_LAST_VM=""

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
    service_keys="$(python3 -I "$AI_VAULT_HOME/bin/ai-proxy" --print-service-keys "${proxy_args[@]}")" || return 1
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
  local workspace config isolate seal guard REPLY
  _ai_vault_protection network_isolation || return 1
  isolate="$REPLY"
  # Every VM is sealed when it starts, so that the switch works later without a restart. While isolation
  # is off, its web gate is open. AI_VAULT_LIVE_SWITCH=off gives it a normal network instead.
  seal=1
  [[ "${AI_VAULT_LIVE_SWITCH:-on}" != off ]] || seal="$isolate"
  _ai_vault_protection live_mount_guard || return 1
  guard=$(( REPLY && ! copy_mode ))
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

  if [[ "$vm_status" == Running ]]; then
    if _ai_vault_is_offline "$vm_name"; then
      (( isolate )) || echo "'$vm_name' was started with network isolation. Web access works through ai-vault; for anything else, run: vault-stop $vm_name" >&2
    elif (( isolate )); then
      echo "Network isolation is on, but '$vm_name' was started without it. Run: vault-stop $vm_name, then try again." >&2
      return 1
    fi
  fi

  # Not earlier: a running VM that was refused above belongs to another session.
  _AI_VAULT_LAST_VM="$vm_name"
  # A desktop app must not keep an SSH alias to a VM that can write to the Mac: remove it before starting.
  if (( ! copy_mode )); then
    rm -f "$HOME/.ssh/ai-vault/$vm_name.config" || {
      echo "Cannot remove SSH host for '$vm_name'; refusing the live mount." >&2
      return 1
    }
  fi
  if [[ "$vm_status" != "Running" ]]; then
    if (( copy_mode )); then
      LIMA_HOME="$AI_VAULT_LIMA" limactl edit "$vm_name" --mount-none --start=false >/dev/null || return 1
    else
      LIMA_HOME="$AI_VAULT_LIMA" limactl edit "$vm_name" --mount-only "${target_dir}:w" --start=false >/dev/null || return 1
    fi
    echo "Starting VM '$vm_name'..."
    _ai_vault_session_state "$vm_name" "starting-$seal-$guard"
    if ! _ai_vault_start_vm "$vm_name" "$seal" "$config"; then
      if (( isolate || ! seal )); then _ai_vault_session_state "$vm_name" ""; return 1; fi
      echo "Starting '$vm_name' with a normal network: turning on network isolation will need a restart." >&2
      LIMA_HOME="$AI_VAULT_LIMA" limactl stop --force "$vm_name" >/dev/null 2>&1 || true
      _ai_vault_session_state "$vm_name" "starting-0-$guard"
      # Read again: the sealed start has set the SSH port.
      config=$(LIMA_HOME="$AI_VAULT_LIMA" limactl list --json "$vm_name") &&
        _ai_vault_start_vm "$vm_name" 0 "$config" || { _ai_vault_session_state "$vm_name" ""; return 1; }
    fi
    (( guard )) || _ai_vault_session_state "$vm_name" ""
  fi

  # In copy mode, rsync $PWD into /workspace inside the VM (zero host mounts!)
  local workdir="$target_dir"
  local ssh_cfg="$AI_VAULT_LIMA/$vm_name/ssh.config"
  if (( copy_mode )); then
    workdir="$workspace"
    _ai_vault_copy_workspace "$vm_name" "$target_dir" "$refresh_copy" "$workspace" || return 1
  fi

  local activity=""
  _ai_vault_activity_start --where vault --vm "$vm_name" --os "$os" --mode "$access" --dir "$target_dir" \
    --proxy "$use_proxy" -- "$@"
  activity="$REPLY"

  # Snapshot Git control files before a live-mount session, also when there is no repository yet.
  local git_fp_before=""
  if (( ! copy_mode )); then git_fp_before="$(_ai_vault_git_state "$target_dir" before)"; fi

  # Start host-side credential-injecting reverse proxy + SSH reverse tunnel
  local proxy_pid="" tunnel_pid="" ready_file="" proxy_port="" providers_csv="" gate_pid="" gate_dir=""
  local -a guest_env_args=() gate_env=() forwards=() reply=()
  setopt local_options no_xtrace  # the keys of the proxy and the web gate
  if (( use_proxy )); then
    local cap_token
    cap_token="ai_cap_$(openssl rand -hex 24)"
    # A private folder: nobody else can create the file first and point the session at another port.
    ready_file="$(mktemp -d "${TMPDIR:-/tmp}/ai-proxy.XXXXXX")/ready" || return 1
    # `print` is a builtin, so the keys never appear in process arguments or the environment.
    print -r -- "$service_keys" | AI_PROXY_CAP_TOKEN="$cap_token" python3 -I "$AI_VAULT_HOME/bin/ai-proxy" --keys-stdin \
      --stop-with-pid $$ --bind 127.0.0.1 --port 0 --ready-file "$ready_file" --activity-file "$activity" "${proxy_args[@]}" >/dev/null 2>&1 &
    proxy_pid=$!
    service_keys=""

    if _ai_proxy_wait_ready "$ready_file" "$proxy_pid"; then
      proxy_port="$(jq -r '.port' "$ready_file")"
      providers_csv="$(jq -r '.providers | join(",")' "$ready_file")"
      if [[ -n "$providers_csv" ]]; then
        forwards+=(-R "127.0.0.1:${proxy_port}:127.0.0.1:${proxy_port}")
      else
        kill "$proxy_pid" 2>/dev/null || true
        proxy_pid=""
      fi
    else
      kill "$proxy_pid" 2>/dev/null || true
      proxy_pid=""
    fi
  fi

  if _ai_vault_is_offline "$vm_name" && gate_dir="$(mktemp -d "${TMPDIR:-/tmp}/ai-gate.XXXXXX")" &&
     _ai_vault_gate_start "$gate_dir" 127.0.0.1 "${proxy_pid:+127.0.0.1:$proxy_port}"; then
    gate_pid="$reply[1]"
    forwards+=(-R "127.0.0.1:${reply[2]}:127.0.0.1:${reply[2]}")
    gate_env=("${reply[@]:2}")
  fi
  if (( ${#forwards} )); then
    # The first attempt can fail while a freshly booted guest is still settling.
    local attempt
    for attempt in 1 2 3 4 5; do
      ssh -F "$ssh_cfg" \
        -o ControlMaster=no -o ControlPath=none -o ExitOnForwardFailure=yes \
        -N "${forwards[@]}" "lima-${vm_name}" >/dev/null 2>&1 &
      tunnel_pid=$!
      sleep 0.25
      kill -0 "$tunnel_pid" 2>/dev/null && break
      tunnel_pid=""
      sleep 1
    done
    if [[ -n "$tunnel_pid" && -n "$proxy_pid" ]]; then
      local line
      while IFS= read -r line; do
        [[ -n "$line" ]] && guest_env_args+=("$line")
      done < <(_ai_proxy_build_env_pairs "127.0.0.1" "$proxy_port" "$cap_token" "$providers_csv")
    fi
    if [[ -z "$tunnel_pid" && -n "$gate_pid" ]]; then
      kill "$gate_pid" 2>/dev/null || true
      gate_pid="" gate_env=()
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
    [[ -z "$gate_dir" ]] || rm -rf "$gate_dir"
    [[ -z "$gate_pid" ]] || kill "$gate_pid" 2>/dev/null || true
    [[ -z "$tunnel_pid" ]] || kill "$tunnel_pid" 2>/dev/null || true
    _ai_vault_session_state "$vm_name" ""
    _ai_vault_activity "$activity" end --status 1
    return 1
  fi

  guest_env_args+=("${gate_env[@]}")
  local guard_pid="" guard_dir=""
  _ai_vault_session_state "$vm_name" "open${gate_pid:+ gate}"
  (( ! guard )) || _ai_vault_session_state "$vm_name" "starting-$seal-$guard"
  if (( ! copy_mode )); then  # also while its switch is off: it can be turned on during the session
    # --force: a normal stop asks the guest, which is what we no longer trust at that moment.
    if ! guard_dir="$(mktemp -d "${TMPDIR:-/tmp}/ai-guard.XXXXXX")" || ! _ai_vault_guard_start "$target_dir" "$git_fp_before" "$guard_dir" \
        env LIMA_HOME="$AI_VAULT_LIMA" limactl stop --force "$vm_name"; then
      [[ -n "$guard_dir" ]] && rm -rf "$guard_dir"
      if (( guard )); then
        echo "The live-mount guard did not start, so the session was not started either." >&2
        [[ -n "$gate_pid" ]]   && kill "$gate_pid" 2>/dev/null || true
        [[ -n "$gate_dir" ]]   && rm -rf "$gate_dir"
        [[ -n "$tunnel_pid" ]] && kill "$tunnel_pid" 2>/dev/null || true
        [[ -n "$proxy_pid" ]]  && kill "$proxy_pid" 2>/dev/null || true
        [[ -n "$ready_file" ]] && rm -rf "${ready_file:h}"
        _ai_vault_session_state "$vm_name" ""
        _ai_vault_activity "$activity" end --status 1
        return 1
      fi
    else
      guard_pid="$REPLY"
      _ai_vault_session_state "$vm_name" "guard${gate_pid:+ gate}"
    fi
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
    [[ -n "$gate_pid" ]]   && kill "$gate_pid" 2>/dev/null || true
    [[ -n "$gate_dir" ]]   && rm -rf "$gate_dir" 2>/dev/null || true
    [[ -n "$tunnel_pid" ]] && kill "$tunnel_pid" 2>/dev/null || true
    [[ -n "$proxy_pid" ]]  && kill "$proxy_pid" 2>/dev/null || true
    [[ -n "$ready_file" ]] && rm -rf "${ready_file:h}" 2>/dev/null || true

    _ai_vault_session_state "$vm_name" ""
    if [[ -n "$guard_pid" ]]; then
      # Programs that the agent left running could still write to the folder, so the VM stops while the
      # guard is watching. The check below then sees the final state.
      _ai_vault_protection live_mount_guard 2>/dev/null || REPLY=1  # the switch can have changed
      if (( REPLY )) && [[ ! -s "$guard_dir/report" ]] && ! _ai_vault_other_sessions "$vm_name"; then
        echo "Stopping '$vm_name' (live-mount guard)..." >&2
        _ai_vault_stop_with_guard "$vm_name" "$guard_dir" ||
          echo "WARNING: '$vm_name' did not stop. Run: vault-stop $vm_name" >&2
      fi
      _ai_vault_guard_end "$guard_pid" "$guard_dir"
    fi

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
    --exclude='.[gG][iI][tT]' --exclude='/.[vV][aA][uU][lL][tT][iI][gG][nN][oO][rR][eE]' "${reply[@]}")
  _ai_vault_check_safe_dir "$target_dir" "vault-pull" || return 1
  if (( apply )); then
    [[ -n "$dest_dir" ]] || { echo "--apply requires the reviewed staging directory." >&2; return 1; }
    local copy_state
    copy_state=$(python3 -I "$AI_VAULT_HOME/bin/ai-vault-stage.py" check "$dest_dir" "$target_dir") || return 1
    local -a delete_args=()
    (( ! delete_files )) || delete_args=(--delete)
    if _ai_vault_check_host_base "$target_dir" "$copy_state/.copy-baseline"; then
      python3 -I "$AI_VAULT_HOME/bin/ai-vault-stage.py" check-copy "${AI_VAULT_RSYNC:-$("$AI_VAULT_HOME/bin/ai-sandbox" rsync-path)}" \
        -ac "${copy_filters[@]}" "${dest_dir:A}/files/" "$target_dir/" || return 1
      _ai_vault_rsync_report -ac "${delete_args[@]}" "${copy_filters[@]}" \
        "${dest_dir:A}/files/" "$target_dir/" || return 1
    else
      local pending
      pending=$(_ai_vault_content_delta "${delete_args[@]}" "${copy_filters[@]}" \
        "${dest_dir:A}/files/" "$target_dir/") || return 1
      [[ -z "$pending" ]] || return 1
      echo "Host already contains this reviewed stage; recovering the baseline update."
    fi
    # Advance from the reviewed snapshot, not a possibly concurrently edited host.
    _ai_vault_rsync_report -rlpc --prune-empty-dirs "${delete_args[@]}" "${copy_filters[@]}" \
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
  _ai_vault_rsync_report -az --info=nonreg0 "${copy_filters[@]}" \
    -e "$(_ai_vault_rsync_rsh "$ssh_cfg")" \
    "lima-${vm_name}:$workspace/" "$pull_dir/files/" || return 1
  _ai_vault_rsync_report -anic --delete "${copy_filters[@]}" \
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

# Experimental: let a desktop app (Codex, Claude Desktop) open a copy-mode VM over SSH.
vault-ssh() {
  local os=linux custom_name="" remove=0
  while (( $# > 0 )); do
    case "$1" in
      --os) _ai_vault_os "${2:-}" || return 1; os="$2"; shift 2 ;;
      --name)
        [[ -n "${2:-}" ]] || { echo "--name requires a VM name." >&2; return 1; }
        custom_name="$2"; shift 2 ;;
      --remove) remove=1; shift ;;
      -h|--help) echo "Usage: vault-ssh [--os linux|macos] [--name <vm>] [--remove]"; return 0 ;;
      *) echo "Unknown vault-ssh option: $1" >&2; return 1 ;;
    esac
  done
  [[ -z "$custom_name" ]] || _ai_vault_validate_name "$custom_name" || return 1
  local vm_name="$custom_name"
  if [[ -z "$vm_name" ]]; then
    if [[ "$AI_VAULT_MODE" == shared && $os != macos ]]; then
      vm_name=vault
    else
      vm_name=$(_ai_vault_project "$os") || return 1
    fi
  fi
  local folder="$HOME/.ssh/ai-vault"
  local file="$folder/$vm_name.config"
  if (( remove )); then
    rm -f "$file" || return 1
    echo "Removed the SSH host lima-$vm_name."
    return 0
  fi
  [[ -d "$AI_VAULT_VOL" ]] || { echo "AI Vault is locked." >&2; return 1; }
  local lima_config="$AI_VAULT_LIMA/$vm_name/ssh.config"
  [[ "$lima_config" != *[\"[:cntrl:]]* ]] || { echo "Unsupported characters in the Lima path." >&2; return 1; }
  local config
  config=$(LIMA_HOME="$AI_VAULT_LIMA" limactl list --json "$vm_name") || return 1
  if ! jq -e '(.config.mounts // []) | length == 0' <<<"$config" >/dev/null ||
      [[ ! -e "$AI_VAULT_LIMA/$vm_name/.copy-source" ]]; then
    echo "vault-ssh needs an isolated copy: run 'AI_VAULT_LIVE_SWITCH=off vault --copy --no-proxy true' first." >&2
    return 1
  fi
  if [[ $(jq -r .status <<<"$config") != Running || ! -f "$lima_config" ]]; then
    echo "VM '$vm_name' is not running: run 'AI_VAULT_LIVE_SWITCH=off vault --copy --no-proxy true' first." >&2
    return 1
  fi
  # The web gate of a sealed VM belongs to a vault session. An app that comes in over SSH has no way out.
  if _ai_vault_is_offline "$vm_name"; then
    echo "VM '$vm_name' has a sealed network, so a desktop app could not reach the internet from it." >&2
    echo "If network isolation is on, turn it off in vault-ui. Then run: vault-stop $vm_name" >&2
    echo "and start the VM again with: AI_VAULT_LIVE_SWITCH=off vault --copy --no-proxy true" >&2
    return 1
  fi
  local workspace
  workspace=$(_ai_vault_workspace "$vm_name" "$os" "$config") || return 1

  # ssh uses the first value it finds. The last block keeps the name from resolving elsewhere
  # when the vault is locked and Lima's file is gone.
  (
    umask 077
    mkdir -p "$folder" && print -r -- "# Written by vault-ssh. Remove with: vault-ssh --remove
Host lima-$vm_name
  ForwardAgent no
  ForwardX11 no
  Include \"$lima_config\"

Host lima-$vm_name
  HostName vault-is-locked.invalid" > "$file"
  ) || return 1
  echo "SSH host lima-$vm_name is ready. Project folder in the VM: $workspace"
  if ! grep -Eiq '^[[:space:]]*Include[[:space:]]+ai-vault/\*\.config[[:space:]]*$' "$HOME/.ssh/config" 2>/dev/null; then
    echo "Add this line once, at the top of ~/.ssh/config:"
    echo "  Include ai-vault/*.config"
  fi
  echo "The app runs its agent inside the VM and signs in there, not through ai-proxy."
  echo "Claude Desktop also lets that machine act as you in Claude, connectors included: use only for trusted code."
  echo "These sessions are not in vault-ui. Bring changes back with vault-pull."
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
  LIMA_HOME="$AI_VAULT_LIMA" limactl delete "$vm_name" || return 1
  rm -f "$HOME/.ssh/ai-vault/$vm_name.config" 2>/dev/null || true
}

# Stop ALL running Vault VMs and immediately re-lock/encrypt the volume
# Lima calls a VM Broken when its host process is gone or no longer answers, for example after
# the vault volume was ejected by force. A normal stop cannot reach it. Its disk is kept.
vault-repair() {
  emulate -L zsh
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

# True when these vault arguments only show its help. Keep in step with the option parser of vault:
# everything after the first word that is not an option belongs to the guest command.
_ai_vault_wants_help() {
  while (( $# > 0 )); do
    case "$1" in
      -h|--help) return 0 ;;
      --copy|--refresh-copy|--shared|--project|--rebind|--no-proxy) shift ;;
      --os)   [[ ${2:-} == linux || ${2:-} == macos ]] || return 1; shift 2 ;;
      --name) [[ -n "${2:-}" ]] || return 1; shift 2 ;;
      --github|--service) [[ -n "${2:-}" && "$2" != -* ]] || return 1; shift 2 ;;
      *) return 1 ;;
    esac
  done
  return 1
}

# Single-session convenience: unlock -> run -> lock when no other VMs are running
vault-once() {
  if _ai_vault_wants_help "$@"; then
    vault "$@"
    return $?
  fi
  local rc=0 lock_rc=0
  _AI_VAULT_LAST_VM=""
  vault "$@" || rc=$?
  [[ -d "$AI_VAULT_VOL" ]] || return $rc

  # vault-lock stops every VM, so first make sure that only the VM of this session is running.
  local name names st unknown=0
  local -a others=()
  if names=$(LIMA_HOME="$AI_VAULT_LIMA" limactl list -q); then
    for name in ${(f)names}; do
      [[ "$name" != "$_AI_VAULT_LAST_VM" ]] || continue
      if ! st=$(LIMA_HOME="$AI_VAULT_LIMA" limactl list -f '{{.Status}}' "$name"); then
        unknown=1
      elif [[ "$st" == Running ]]; then
        others+=("$name")
      fi
    done
  else
    unknown=1
  fi
  if (( ${#others} )); then
    echo "Leaving AI Vault unlocked: other VMs are running (${others[*]})." >&2
    return $rc
  fi
  if (( unknown )); then
    echo "Leaving AI Vault unlocked: cannot determine which VMs are running. Run vault-lock to stop them all and lock." >&2
    lock_rc=1
  else
    vault-lock || lock_rc=$?
  fi
  (( rc == 0 )) || return $rc
  return $lock_rc
}

# Initialize golden vault-base VM or upgrade OpenCode v2 across base + ai-ephemeral
vault-init-base() { "$AI_VAULT_HOME/bin/ai-sandbox" init-base "$@"; }
vault-upgrade()   { "$AI_VAULT_HOME/bin/ai-sandbox" upgrade "$@"; }
vault-logs()      { "$AI_VAULT_HOME/bin/ai-sandbox" logs "$@"; }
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
  local stage_dir="" git_fp_before="" stage_tool="$AI_VAULT_HOME/bin/ai-vault-stage.py" isolate guard REPLY
  local container_name="ai-tmp-$$-$RANDOM" watched=none
  local -a net_args=()

  if (( live_mount && copy_mode )); then
    echo "Choose either '.' (live mount) or '--copy' (isolated copy), not both." >&2
    return 1
  fi

  if (( live_mount )); then
    _ai_vault_check_safe_dir "$target_dir" "ai-tmp" live || return 1
  elif (( copy_mode )); then
    _ai_vault_check_safe_dir "$target_dir" "ai-tmp" || return 1
  fi
  _ai_vault_protection network_isolation || return 1
  isolate="$REPLY"
  _ai_vault_protection live_mount_guard || return 1
  guard=$(( REPLY && live_mount ))

  # Only now, because this can create the network. Sealed also while isolation is off, with an open web gate,
  # if this Mac can do it.
  if (( isolate )); then
    _ai_vault_tmp_network_ready || return 1
  elif [[ "${AI_VAULT_LIVE_SWITCH:-on}" != off ]] && _ai_vault_tmp_network_ready >/dev/null 2>&1; then
    isolate=1
  fi
  if (( isolate )); then
    net_args=(--network "$_ai_vault_tmp_network" --no-dns)
  else
    # no-aaaa: the container network has no IPv6 route, and its DNS relay fails on long IPv6 answers.
    net_args=(--dns-option no-aaaa)
  fi

  if (( live_mount )); then
    mount_args=(-v "$target_dir:/workspace" -w /workspace)
    git_fp_before="$(_ai_vault_git_state "$target_dir" before)"
  elif (( copy_mode )); then
    AI_VAULT_RSYNC="${AI_VAULT_RSYNC:-}" "$AI_VAULT_HOME/bin/ai-sandbox" check-rsync || return 1
    local -a reply
    _ai_vault_transfer_filters "$target_dir" || return 1
    copy_filters=("${reply[@]}")
    stage_dir="$(mktemp -d "${TMPDIR:-/tmp}/ai-tmp-copy.XXXXXX")" || return 1
    [[ -n "${AI_VAULT_RSYNC:-}" ]] || AI_VAULT_RSYNC=$("$AI_VAULT_HOME/bin/ai-sandbox" rsync-path) || return 1
    local -a copy_args=(-a --info=nonreg0 --safe-links --no-specials --no-devices "${copy_filters[@]}" "$target_dir/" "$stage_dir/")
    # Host links and special files that stay behind are not deletions, and the guest cannot replace them.
    local skipped=""
    local -a skipped_paths=()
    skipped=$(python3 -I "$stage_tool" skipped "$AI_VAULT_RSYNC" "${copy_args[@]}") &&
      _ai_vault_rsync "${copy_args[@]}" || { rm -rf "$stage_dir"; return 1; }
    [[ -z "$skipped" ]] || skipped_paths=("${(@0)${skipped%$'\0'}}")
    if (( ${#skipped_paths} )); then
      print -ru2 -- "Not copied, and left alone on return: ${#skipped_paths} special files or links that leave the project (at most 20 shown):"
      print -rl -- "${(@q+)skipped_paths[1,20]}" | python3 -I "$stage_tool" escape >&2
      copy_filters+=("${(@)skipped_paths/#/--filter=- }")
    fi
    mount_args=(-v "$stage_dir:/workspace" -w /workspace)
  fi

  local activity="" access=none
  (( ! live_mount )) || access=live
  (( ! copy_mode )) || access=copy
  _ai_vault_activity_start --where tmp --mode "$access" --dir "$target_dir" --proxy "$use_proxy" -- "${cmd[@]}" "$@"
  activity="$REPLY"

  # Start host-side credential-injecting reverse proxy (CIDR-restricted to container vmnet subnet)
  local proxy_pid="" ready_file="" proxy_port="" gate_pid="" gate_dir=""
  local -a env_args=() reply=()
  local bridge_ip bridge_subnet cap_token network=default
  setopt local_options no_xtrace  # the keys of the proxy and the web gate
  if (( use_proxy || isolate )); then
    (( ! isolate )) || network="$_ai_vault_tmp_network"
    if ! read -r bridge_ip bridge_subnet < <("$AI_VAULT_HOME/bin/ai-sandbox" container-net "$network"); then
      echo "The address of the container network $network is not known." >&2
      [[ -z "$stage_dir" ]] || rm -rf "$stage_dir"
      _ai_vault_activity "$activity" end --status 1
      return 1
    fi
  fi
  if (( use_proxy )); then
    cap_token="ai_cap_$(openssl rand -hex 24)"
    ready_file="$(mktemp -d "${TMPDIR:-/tmp}/ai-proxy-tmp.XXXXXX")/ready" || return 1

    AI_PROXY_CAP_TOKEN="$cap_token" python3 -I "$AI_VAULT_HOME/bin/ai-proxy" \
      --stop-with-pid $$ --bind "$bridge_ip" --port 0 \
      --allow-cidr "$bridge_subnet" --fallback-bind-any \
      --ready-file "$ready_file" --activity-file "$activity" >/dev/null 2>&1 &
    proxy_pid=$!

    if _ai_proxy_wait_ready "$ready_file" "$proxy_pid"; then
      local providers_csv line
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

  if (( isolate )) && gate_dir="$(mktemp -d "${TMPDIR:-/tmp}/ai-gate.XXXXXX")" &&
     _ai_vault_gate_start "$gate_dir" "$bridge_ip" "${proxy_pid:+$bridge_ip:$proxy_port}" --allow-cidr "$bridge_subnet" --fallback-bind-any; then
    gate_pid="$reply[1]"
    local pair
    for pair in "${reply[@]:2}"; do env_args+=(-e "$pair"); done
  fi

  local -a tty_args=(-i)
  [[ -t 0 && -t 1 ]] && tty_args=(-it)

  local guard_pid="" guard_dir=""
  if (( live_mount )); then
    if ! guard_dir="$(mktemp -d "${TMPDIR:-/tmp}/ai-guard.XXXXXX")" ||
       ! _ai_vault_guard_start "$target_dir" "$git_fp_before" "$guard_dir" container kill "$container_name"; then
      [[ -n "$guard_dir" ]] && rm -rf "$guard_dir"
      watched=0
      if (( guard )); then
        echo "The live-mount guard did not start, so the session was not started either." >&2
        [[ -n "$gate_pid" ]]   && kill "$gate_pid" 2>/dev/null || true
        [[ -n "$gate_dir" ]]   && rm -rf "$gate_dir"
        [[ -n "$proxy_pid" ]]  && kill "$proxy_pid" 2>/dev/null || true
        [[ -n "$ready_file" ]] && rm -rf "${ready_file:h}"
        _ai_vault_activity "$activity" end --status 1
        return 1
      fi
    else
      guard_pid="$REPLY" watched=1
    fi
  fi

  local run_status=0 prev_profile="${ITERM_PROFILE:-Default}"
  {
    _iterm_set_profile "AI Ephemeral"
    container run --rm --name "$container_name" "${tty_args[@]}" --cpus "$AI_TMP_CPUS" --memory "$AI_TMP_MEMORY" "${net_args[@]}" \
      --label "ai-vault.isolated=$isolate" --label "ai-vault.guard=$watched" --label "ai-vault.gate=${gate_pid:+1}" \
      "${mount_args[@]}" "${env_args[@]}" \
      ai-ephemeral "${cmd[@]}" "$@" || run_status=$?
  } always {
    _iterm_set_profile "$prev_profile"
    [[ -n "$gate_pid" ]]   && kill "$gate_pid" 2>/dev/null || true
    [[ -n "$gate_dir" ]]   && rm -rf "$gate_dir" 2>/dev/null || true
    [[ -n "$proxy_pid" ]]  && kill "$proxy_pid" 2>/dev/null || true
    [[ -n "$ready_file" ]] && rm -rf "${ready_file:h}" 2>/dev/null || true

    [[ -z "$guard_pid" ]] || _ai_vault_guard_end "$guard_pid" "$guard_dir"
    if (( live_mount )); then
      _ai_vault_git_warn "$target_dir" "$git_fp_before" "$(_ai_vault_git_state "$target_dir" after)" "$activity"
    fi

    local delta="" extra=""
    if [[ -n "$stage_dir" && -d "$stage_dir" ]]; then
      # Names and links in the copy come from the guest. rsync escapes control characters and does not
      # follow links; `diff` does neither, so a file name could send commands to the terminal.
      local -a git_filters=(--safe-links --no-specials --no-devices --exclude='.git' --exclude='.[gG][iI][tT]')
      local -a return_args=(-ac --info=nonreg0 "${git_filters[@]}" --exclude='/.[vV][aA][uU][lL][tT][iI][gG][nN][oO][rR][eE]' "${copy_filters[@]}" "$stage_dir/" "$target_dir/")
      if ! delta="$(_ai_vault_content_delta --delete "${return_args[@]:1}")" ||
         ! extra="$(_ai_vault_content_delta "${git_filters[@]}" "$stage_dir/" "$target_dir/")"; then
        (( run_status )) || run_status=1
        print -ru2 -- "Could not compare the copy with $target_dir. The edited copy is kept at: $stage_dir"
      elif [[ -z "$delta$extra" ]]; then
        rm -rf "$stage_dir"
      elif (( apply_copy )); then
        if python3 -I "$stage_tool" apply-copy "$AI_VAULT_RSYNC" "${return_args[@]}" &&
           extra="$(_ai_vault_content_delta "${git_filters[@]}" "$stage_dir/" "$target_dir/")"; then
          echo "Applied non-.git changes from ephemeral copy into $target_dir."
          if [[ -z "$extra" ]]; then
            rm -rf "$stage_dir"
          else
            echo "Excluded files were not applied:"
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
        [[ -n "$delta" ]] || { echo "Only excluded files changed. They are never applied:"; print -r -- "$extra"; }
        echo ""
        echo "Staged copy kept at: $stage_dir"
        # The printed command repeats the check, in case the stage is edited before it runs.
        if python3 -I "$stage_tool" check-copy "$AI_VAULT_RSYNC" "${return_args[@]}"; then
          print -r -- "To apply non-.git changes: $(python3 -I "$stage_tool" quote python3 -I "$stage_tool" apply-copy "$AI_VAULT_RSYNC" "${return_args[@]}")"
        else
          (( run_status )) || run_status=1
          print -ru2 -- "This copy is not safe to apply. Review it by hand."
        fi
      fi
    fi
    print -r -- "$delta"$'\n'"$extra" | _ai_vault_activity "$activity" end --status "$run_status" --itemized
  }
  return "$run_status"
}
