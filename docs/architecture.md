# Architecture & Threat Model

`ai-vault` treats every AI agent session (Lima guest VM or Apple `container` microVM) as **untrusted** from the macOS host's point of view.

---

## Trust Zones

| Zone | Trust Assumption |
| :--- | :--- |
| **macOS Host & Keychain** | Trusted. Holds raw cloud API keys, host SSH keys (`~/.ssh`), and runs `ai-proxy`. |
| **Encrypted Sparse Bundle (`~/.ai-vault.sparsebundle`)** | Trusted at rest (AES-256 APFS). Unmounted and inaccessible without passphrase once `vault-lock` runs. |
| **Guest VM / MicroVM** | **Untrusted.** Agents have broad execution rights inside the guest (including `sudo` in Lima VMs). Guest RAM, disk, env vars, and network egress are assumed inspectable by prompt-injected code. |
| **Mounted / Pulled Workspace Files** | **Untrusted.** Live mounts give real-time IDE ergonomics at the cost of allowing the guest to edit `$PWD`. Use `--copy` + `vault-pull` for untrusted repos. |

---

## Security Controls

### 1. Host-Side Credential-Injecting Proxy (`bin/ai-proxy`)
Without a proxy, any raw `ANTHROPIC_API_KEY` / `OPENAI_API_KEY` placed inside a VM or container environment can be read and exfiltrated by a prompt-injected agent.

With `ai-proxy`:
- Raw keys are loaded directly from macOS Keychain on the host and **never enter the guest**.
- Each session generates a fresh 256-bit capability token (`ai_cap_<hex>`), verified in constant time (`hmac.compare_digest`). Exfiltrating the capability token off-host is useless.
- **Default-deny route allowlist** (all other methods/paths return `403`; path traversal, double encoding and encoded control characters are rejected):

| Prefix | Pinned Upstream | Injected Header | Allowed Routes |
| :--- | :--- | :--- | :--- |
| `/anthropic` | `https://api.anthropic.com` | `x-api-key` | `POST /v1/messages`, `POST /v1/messages/count_tokens` |
| `/openai` | `https://api.openai.com` | `Authorization: Bearer` | `POST /v1/responses`, `POST /v1/chat/completions` |
| `/gemini` | `https://generativelanguage.googleapis.com` | `x-goog-api-key` | `POST /v1beta/models/*:generateContent`, `*:streamGenerateContent` |
| `/openrouter` | `https://openrouter.ai/api` | `Authorization: Bearer` | `POST /v1/chat/completions`, `POST /v1/responses` |
| `/ollama` | `https://ollama.com` (Ollama Cloud) | `Authorization: Bearer` | `POST /v1/chat/completions`, `POST /v1/responses`, `POST /v1/messages` |
| `/github` (only with `--github owner/repo`) | `https://api.github.com/repos/<owner>/<repo>` | `Authorization: Bearer` | `GET` for `/issues`, `/pulls`, `/actions/runs` and selected subpaths (`GITHUB_ALLOW` in `bin/ai-proxy`) |
| `/<name>` (only with `--service <name>`) | `url` from the host's `services.json` | Set per service | `allow` rules from `services.json` |

OpenCode ignores most `*_BASE_URL` variables, so it also gets the proxy addresses through `OPENCODE_CONFIG_CONTENT`. Its
background server keeps the address and token of the session that started it. `oc` therefore starts it with `--standalone`.
In a `vault` shell, use `opencode --standalone`.

Services use the same rules as `--github`. The definition file and the key stay on the host. Every
`vault` and `ai-tmp` start is refused if the project contains that file or a symbolic link that leads to it, or
if the file has a hard link. This also applies without `--service`, because a guest could change the rules for a later session. The pinned URL
includes the account or repository, so guest input never selects it. Redirects are passed back, not followed.

A service key comes from Keychain, or from the service's `key_command` (1Password, Proton Pass, KeePassXC or any
other program). `vault` runs `ai-proxy --print-service-keys` in the foreground, before the VM is touched, so the
password manager can ask to unlock. The command runs on the host without a shell and starts in the home folder.
The keys are held in a shell variable and passed to the background proxy through a pipe (`--keys-stdin`), never
through process arguments, the environment or a file. A failing command stops the start; there is no fallback to
Keychain. The guest cannot change the command, because it is part of the protected `services.json`.

- Headers that some servers use to replace the method, path or host (`X-HTTP-Method-Override`, `X-Original-URL`, `X-Forwarded-*`, names with underscores) are dropped. Bodies are limited to 64 MB each and 256 MB per session, connections to 64.
- **Known limit:** the capability token is visible in the process arguments of `limactl` and `container` while a session runs. On a Mac with several logged-in users, another user could read it and use the proxy until the session ends.
- **Lima transport:** `ai-proxy` binds strictly to `127.0.0.1:<ephemeral-port>` and is exposed into the guest via a dedicated `ssh -R` reverse tunnel (`ControlMaster=no`) torn down in the zsh `always` block.
- **Apple `container` transport:** `ai-proxy` binds to the `container` vmnet bridge (`192.168.64.1` on the default network, or the gateway of the `ai-vault-isolated` `--internal` host-only network when sealed, falling back to `0.0.0.0` with strict `--allow-cidr <subnet>` socket source-IP filtering) + capability token auth.

### 2. Copy Mode vs. Live-Mount Mode (`.git` & Exclusions Protection)
- **Live-mount (`vault` / `oc` / `ai-tmp .`):** Fast two-way sync with your Mac IDE. On entry and exit, `bin/ai-vault-git-fingerprint.py` records every file that can make host Git run a program: `config`, `config.worktree`, hooks, `core.hooksPath` and `include.path` targets inside the project, `commondir`/`gitdir` pointers, submodules, worktrees, nested and bare repositories, and a `.git` that did not exist before. A difference is reported with the file names. Only the first 16 MiB of a file are hashed; for a larger file its size and change time count too, and a larger Git config fails the check. By default this detects changes at session exit; enabling the **Live-mount guard** switch (`bin/ai-vault-live-guard.py`) continuously polls every ~1 second and immediately stops the VM or container on tamper. Switching a marked copy VM back to a live mount requires explicit `vault --rebind`.
- **Copy mode (`vault --copy` / `oc --copy` / `ai-tmp --copy`):** Zero host mounts (`--mount-none`) using upstream `rsync >= 3.5.2`. Persistent VMs initialize `/workspace` once with `config/copy-excludes` + optional `.vaultignore` and track a host baseline + `.copy-generation`. `vault-pull` seals a private snapshot (`files/` + `receipt.json`, skipping devices, special files, `.vaultignore`, and `.git` in any ASCII case) for offline `vault-pull --apply [--delete] <stage>`.
- **Host path & network guardrails:** Host-side Python (including `bin/ai-proxy`) runs with `-I`, so that files in the project are never imported as modules. Both `vault` and `ai-tmp` refuse to mount or copy `/`, `~` or any folder above it, `/System`, `~/Library` (except folders below `Mobile Documents` and `CloudStorage`), credential folders (`~/.ssh`, `~/.aws`, `~/.gnupg` and others), the vault volume, bundle and Lima folder, or any directory containing `services.json` or `settings.json` or a link to one of them (or when one has a hard link). Persistent VMs enforce Lima >= 2.3 with `networkOpts.hostLoopback: false` (VZ without `user-v2`) to block guest access to Mac `127.0.0.1` services. In a sealed VM, the Lima host process can open connections to one port only, its own SSH forward into the guest, because `localhost` in a macOS sandbox covers the LAN address of the Mac too.

### 3. Per-Project VM Isolation & Socket Path Budget
- Each project gets its own cloned Lima VM named `p-<slug>-<4-char-hash>` (Linux) or `m-<slug>-<4-char-hash>` (macOS, max 21 chars), cloned copy-on-write from a stopped golden template (`vault-base` with **Rosetta `x86_64`**, or `vault-base-macos`). Both golden template names are reserved.
- Maximum Unix socket path length: `/Volumes/AIVault/lima/<21 chars>/sock/ssh.sock` = 61 bytes, safely below macOS's 104-byte `SUN_LEN` limit.

### 4. Operational Hygiene
- Never forward `SSH_AUTH_SOCK` into VMs or containers.
- Commit local work before running unattended agent tasks on a live-mounted `$PWD`.
- Perform `git push` from your Mac host (or use a fine-grained single-repo token).

### 5. Activity Log & Dashboard (`vault-ui`)
- **Recorded on the host only.** `shell/ai-sandbox.zsh` writes the start, end, exit status and changed files of a session. `ai-proxy` reads the tool calls in the provider's answers while they stream through (Anthropic Messages, OpenAI Responses and Chat Completions, Gemini), and writes calls to other services and refused requests. For readable answers it reduces `Accept-Encoding` to `gzip` or `identity`; the bytes are passed on unchanged. A guest has no access to the log.
- **What a guest can influence:** `User-Agent` (the agent name) and whether a result is reported as done or failed. The tool calls come from the provider. They show what was requested, not that it ran or what a program did afterwards. Host file dates are limited to the session time. A write that restores size and date is listed as "touched" because of its `ctime`.
- **Limits:** Each kind of event has its own budget (for example 500 refused requests), so a flood of one kind cannot push out another. The number of missing events is recorded. Answers over 8 MB are passed on but marked as not read. A failure of the log never stops a session.
- **Storage:** `<vault volume>/activity/<session>.jsonl`, mode 0600, opened only for each write so that the volume can be ejected. Secrets known to the proxy are replaced, others by patterns (best effort). During a live-mount session, `<session>.jsonl.files` also holds the names, sizes and dates of all project files, without replacing anything in the names. It is removed at the end. After an interrupted session it stays until its log is deleted.
- **Settings and deletion:** `vault-logs` and the dashboard change `activity_log` and `activity_keep_days` (1, 7, 30 or missing for forever) in `~/.config/ai-vault/settings.json` and keep other entries. There is no background job: expired logs are deleted in `command_start`, and a failure there never stops the session. Only regular files with a session name, directly in the `activity` folder, are deleted. The folder is opened without following links, and everything is done relative to it. A log without an end is kept while the process of its Terminal exists; an unreadable log is kept for a day. In the dashboard, turning the log off, a shorter time and deleting need a confirmation in a macOS window.
- **Page:** `bin/ai-vault-ui.py` binds to `127.0.0.1`, which guests cannot reach, checks `Host` against DNS rebinding and needs a random key per run. The key is in the URL fragment and is moved to `sessionStorage`. A strict Content Security Policy allows only the page's own files, and logged text is inserted only as text. The server keeps running while the vault is unlocked, also when the page is in the background. It stops after 15 minutes with a locked vault and no page.
- **Buttons:** `POST /api/action` also needs the page's own `Origin`. The body holds only the name of an action from a fixed list and, for some, a target that must be a known provider or an existing VM (`bin/ai_vault_actions.py`). One action runs at a time.
- **Secrets, folders and confirmations** come from macOS windows (`osascript`), never from the page. Passphrases and keys go to `diskutil` and `ai-sandbox keys` through stdin, not as arguments, and are not in the output shown on the page. So code that got the page's key could still open windows, stop machines or start a throwaway one, but not read a secret or delete a machine or key without the user. The passphrase is in the memory of the local server and `osascript` while it is used.
- **Create your vault** never replaces an existing bundle. **Set up again** replaces only `vault-base`, after a confirmation. A base VM whose first setup fails is removed, because it would look ready.
- **Terminal commands** are written to a mode 0700 file in a private temporary folder and opened with `open`, so the app needs no permission to control Terminal. Folder and names are quoted.

### 6. Protection Switches & Experimental `vault-ssh`
- **Network isolation & live-switching web gate (`bin/ai-vault-gate.py`, `bin/ai_vault_switches.py`):** By default (`AI_VAULT_LIVE_SWITCH=on`), Lima VMs start under a macOS `sandbox-exec` profile that denies all outbound network traffic and DNS (`mDNSResponder` / `com.apple.dnssd.service`) except the VM's single ephemeral `ssh.localPort` on `localhost` (blocking direct internet egress and Mac LAN-IP services such as SSH/file sharing). `ai-tmp` uses an Apple `container` `--internal` host-only network (`ai-vault-isolated`) with `--no-dns`. While `network_isolation` is off, `ai-vault-gate.py` exposes an authenticated HTTP/HTTPS `CONNECT` proxy (`192`-bit per-session token, 64 KiB header cap) that resolves destinations on the host and connects only to verified global, non-multicast, non-reserved IPs (blocking loopback, RFC1918, CGNAT, link-local, IPv4-mapped/6to4/NAT64, and DNS rebinding). Flipping `network_isolation` on immediately drops active gate connections and refuses new ones; flipping either switch **off** requires native macOS confirmation (`osascript`). Damaged `settings.json` fails closed (treated as on).
- **Live-mount guard (`bin/ai-vault-live-guard.py`):** Runs `ai-vault-git-fingerprint.py` every ~1 second during live-mount sessions when enabled (or follows the switch live), immediately force-stopping the Lima VM (`limactl stop --force`) or killing the Apple container (`container kill`) on Git tamper or 3 consecutive read failures, and stopping the VM when its last session ends.
- **Experimental `vault-ssh`:** Generates a `0600` OpenSSH snippet in `~/.ssh/ai-vault/<vm>.config` only for running, unsealed (`AI_VAULT_LIVE_SWITCH=off`) copy-mode VMs, setting `ForwardAgent no` and `ForwardX11 no` before `Include "<lima ssh.config>"`, plus a trailing `HostName vault-is-locked.invalid` fallback. Switching a VM to live mount deletes the alias (and refuses the live mount if removal fails); `vault-rm` also cleans up the alias.

## Experimental macOS project VMs

A separate stopped `vault-base-macos` supplies short `m-` project names.
Both golden names are reserved. Keep the base free of sign-ins and signing
material. Clones can inherit the guest password, SSH host keys, Keychain and
other local state. Automated readiness checks cannot detect every credential.
Treat guest administrator access and all agents in one VM as one trust zone.

The macOS guest uses VZ plain mode with no configured host mounts. Lima supplies
the guest home. The workspace and refresh archives live there, and a host marker
detects changes to the workspace path. The same copy, snapshot and recovery
rules apply. By default (`AI_VAULT_LIVE_SWITCH=on`), macOS VMs are also sealed
via the web gate (blocking LAN access); with `AI_VAULT_LIVE_SWITCH=off`, host
loopback protection still leaves LAN and internet access possible.
Review Xcode build phases, project.pbxproj, xcconfig, schemes, Package.swift
and any returned executables before running them on the host.
