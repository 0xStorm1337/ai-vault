<img src="ui/icon.svg" alt="" width="96" align="right">

# ai-vault

Run AI coding agents (OpenCode, Claude Code, Codex, and others) in isolated, encrypted virtual machines on your **Apple Silicon Mac (macOS 26+)** without exposing your home folder, SSH keys, local Mac services, or raw API keys.

**[Website & Full Docs](https://0xstorm1337.github.io/ai-vault/)** · **[Commands](https://0xstorm1337.github.io/ai-vault/commands.html)** · **[Architecture & Security](https://0xstorm1337.github.io/ai-vault/security.html)** · **[Security Policy](SECURITY.md)**

<p align="center">
  <img src="docs/assets/vault-ui-demo.gif" alt="ai-vault dashboard walkthrough: Activity overview, live session timeline, blocked proxy requests, one-click Controls, and Light/Dark mode" width="860">
  <br>
  <sub>Local <code>vault-ui</code> dashboard running on <code>127.0.0.1</code> - try it anytime with <code>vault-ui --demo</code></sub>
</p>

---

## Why Use ai-vault?

- **Only your current project is visible.** Agents never see `~`, `~/.ssh`, `~/Library`, credential folders, other repos, or personal files.
- **Encrypted at rest.** Persistent VMs live inside an AES-256 encrypted disk image (`~/.ai-vault.sparsebundle`). Unlock it with your passphrase when you work; run `vault-lock` when you're done and every VM is verified stopped and re-encrypted.
- **API & service keys stay on your Mac.** A host-side proxy (`ai-proxy`) keeps your real keys in macOS Keychain (or 1Password / Proton Pass / KeePassXC) and hands the VM only a temporary session token locked to strictly allowed API routes.
- **Live activity dashboard & protection switches (`vault-ui`).** See every command, file edit, web call, and blocked request recorded on the host, manage everything with one-click buttons, and toggle **Network isolation** or **Live-mount guard** without restarting.
- **Safe for both everyday coding and untrusted repos.** Use a live folder mount for instant IDE sync, or `--copy` mode for zero host mounts with offline review-before-apply snapshots (`vault-pull`).
- **Fast throwaway sandboxes (`ai-tmp`) & experimental macOS VMs (`--os macos`).** Spin up disposable Linux microVMs in under a second, or isolated macOS VMs for Xcode and iOS Simulator inside the same vault.

---

## How It Works

```mermaid
flowchart LR
  subgraph Host["Your Mac (Trusted)"]
    KC["macOS Keychain or Password Manager"]
    SV["services.json and settings.json"]
    PX["ai-proxy and ai-vault-gate"]
    UI["vault-ui Dashboard and Activity Log"]
    SB["ai-vault.sparsebundle - Encrypted Disk"]
    IDE["Mac Editor and Terminal"]
    KC --> PX
    SV -.->|"rules and switches"| PX
    PX --> UI
  end

  subgraph Vault["Encrypted Vault VMs (Lima)"]
    V1["Linux Project VM - Live or Copy"]
    V2["macOS Project VM - Copy only"]
  end

  subgraph Tmp["Throwaway MicroVM (Apple container)"]
    C1["ai-tmp - Under 1s, deleted on exit"]
  end

  SB -.->|"unlocked at /Volumes/AIVault"| Vault
  V1 -->|"SSH tunnel + temp token"| PX
  V2 -->|"SSH tunnel + temp token"| PX
  C1 -->|"vmnet + temp token"| PX
  IDE -.->|"live folder or vault-pull"| V1
  IDE -.->|"vault-pull"| V2
```

---

## Quick Setup

### Requirements
- Apple Silicon Mac (`arm64`) running **macOS 26+**
- [Homebrew](https://brew.sh)
- Apple's **Rosetta** (`./install.sh` starts its installation if it is missing)
- **Lima 2.3+** and **upstream `rsync` 3.5.2+** (installed automatically by `./install.sh`; macOS's built-in `openrsync` is not used)
- *(Optional)* **iTerm2** for automatic subtle background tinting and corner badges (`VAULT VM` / `EPHEMERAL`)

### Install with the disk image

Open `ai-vault.dmg`, drag **ai-vault** into Applications and open it there. It installs its tools with [Homebrew](https://brew.sh) in a Terminal window the first time. To update, replace the app with a newer one. Continue with Step 2.

Check the download first, with `SHA256SUMS` from the same release in the same folder:

```bash
shasum -a 256 -c SHA256SUMS --ignore-missing
```

It has to say `OK`. This finds a damaged or swapped file. It does not prove who made it: somebody who can change the release can change the list too. The app is not yet signed with an Apple Developer ID or notarized, so macOS asks you to allow it under **System Settings > Privacy & Security**. `packaging/build.sh <version>` builds the same files from source.

### Step 1: Install from Source
```bash
git clone https://github.com/0xStorm1337/ai-vault.git
cd ai-vault
./install.sh
source ~/.zshrc
```

### Step 2: Set Up with Buttons
Open the **ai-vault** app (Spotlight, or run `vault-ui`) and follow the steps on the page: **Create your vault**, **Unlock it**, **Set up the first virtual machine**, **Add an API key**. Passphrases and keys are typed in macOS windows, not in the page.

That's all. Steps 3 and 4 are the same in Terminal, if you prefer commands.

### Step 3: Create Your Encrypted Vault Disk in Terminal
Choose a strong passphrase when prompted. **Do not** save it to Keychain if you want the vault to require your passphrase every time you unlock it.

*(Use `--size 300g` instead of `150g` if you also plan to run experimental macOS VMs.)*

```bash
diskutil image create blank --encrypt --format UDSB --size 150g \
  --volumeName AIVault --fs APFS ~/.ai-vault.sparsebundle

diskutil image attach ~/.ai-vault.sparsebundle
vault-init-base
```

`vault-init-base` creates one clean Ubuntu base VM (`vault-base`) with dev tools, Node, OpenCode v2, and Rosetta. Every project VM clones from it in seconds.

### Step 4: Save Your Cloud API Keys in Terminal
Your keys are stored in **macOS Keychain** and never enter any VM.

```bash
ai-keys set anthropic     # prompts with hidden input (supports keys up to 1,000 chars)
ai-keys set openai
ai-keys set gemini
ai-keys set openrouter
ai-keys set ollama        # Ollama Cloud, key from https://ollama.com/settings/keys

ai-keys list              # check which keys are saved
ai-keys rm <name>         # delete a saved key
```

---

## Everyday Commands

Each command below also has a button on the **Controls** page of the ai-vault app (`vault-ui`).

### 1. Persistent Project VMs (`vault` and `oc`)
Run these from inside any project folder:

| Command | What it does |
| :--- | :--- |
| `oc` | Unlock vault (if needed), start this project's VM, and launch OpenCode |
| `vault` | Same, but opens a normal Linux shell in your project folder |
| `vault-once` | Run a single `vault` session, then lock the vault if no other VMs are running |
| `oc --copy` / `vault --copy` | Work on an isolated copy of your folder (zero host mounts) |
| `vault-pull` | Stage copy-mode edits for offline review (`vault-pull --apply <dir>` to apply) |
| `vault-copy-excludes` | Preview every file that `--copy` skips (`config/copy-excludes` + `.vaultignore`) |
| `vault --name worker-2` | Start a second independent VM for the same project |
| `oc --shared` | Use one shared `vault` VM instead of one VM per project |
| `vault-ls` | List all VMs, their status, CPU/RAM, and mounted folders |
| `vault-ui` | Open the dashboard (**Activity**, **Controls**, **Protection**; `--demo` uses sample data) |
| `vault-logs` | View or change activity log retention, turn logging on/off, or clean old logs |
| `vault-ssh` | *(Experimental)* Expose a running unsealed copy-mode VM over SSH for Codex / Claude Desktop |
| `vault-stop` | Stop the current project's VM (or `vault-stop --all` for every VM) |
| `vault-repair <vm>` | Force-stop a VM that Lima shows as `Broken`, so that it can start again. Its disk is kept |
| `vault-rm` | Delete the current project's VM (or `vault-rm <name>`) |
| `vault-lock` | Verify every VM is stopped, then lock and re-encrypt the vault disk |
| `vault-upgrade` | Update OpenCode in `vault-base` and rebuild the `ai-tmp` image |

> **Tip:** Both `vault-base` and `vault-base-macos` are protected templates—`vault` and `vault-rm` refuse to touch them unless you pass `--force` to `vault-rm`.

### 2. Throwaway MicroVMs (`ai-tmp`)
Need a quick, disposable sandbox that vanishes as soon as you quit?

| Command | What it does |
| :--- | :--- |
| `ai-tmp` | Pure research microVM with **zero access** to Mac files, deleted on exit |
| `ai-tmp .` | Live-mount **only** your current folder at `/workspace`, deleted on exit |
| `ai-tmp --copy` | Work on an isolated copy of your folder, without the files listed by `vault-copy-excludes`, and show a diff on exit |
| `ai-tmp --copy --apply` | Same, and automatically copy safe changes back to your Mac on exit |
| `ai-tmp shell` | Drop into `bash` instead of OpenCode |

When returning files from `ai-tmp --copy`, devices, special files (FIFOs/sockets), and `.git` entries (any letter case) are always skipped. Links on your Mac that point outside the project, and special files, are not copied in; `ai-tmp` lists them and leaves them alone on return. Before anything is applied, by `--apply` or by the printed command, the copy is checked for disguised `.git` names and for names that would replace an excluded file on your Mac. If `--apply` hits an error, your edited copy is kept and its path is printed so nothing is lost. Files on the exclusion list (`config/copy-excludes` and `.vaultignore`) are never applied; if the agent created some, the copy is kept too.

---

## The ai-vault App (`vault-ui`)

```bash
vault-ui          # opens the dashboard in your browser
vault-ui --demo   # the same with sample data, works before you set anything up
```

You can also open the **ai-vault** app with Spotlight or keep it in the Dock. `./install.sh` puts it in `~/Applications`.

<table>
  <tr>
    <td align="center" width="50%">
      <picture>
        <source media="(prefers-color-scheme: dark)" srcset="docs/assets/vault-ui-activity-dark.png">
        <source media="(prefers-color-scheme: light)" srcset="docs/assets/vault-ui-activity-light.png">
        <img alt="ai-vault Activity Overview" src="docs/assets/vault-ui-activity-dark.png">
      </picture>
      <br><sub><b>Activity</b> — live sessions, timeline, changed files &amp; alerts</sub>
    </td>
    <td align="center" width="50%">
      <picture>
        <source media="(prefers-color-scheme: dark)" srcset="docs/assets/vault-ui-controls-dark.png">
        <source media="(prefers-color-scheme: light)" srcset="docs/assets/vault-ui-controls-light.png">
        <img alt="ai-vault Controls" src="docs/assets/vault-ui-controls-dark.png">
      </picture>
      <br><sub><b>Controls</b> — guided setup, Keychain keys, VMs &amp; launchers</sub>
    </td>
  </tr>
</table>

**Controls** has the setup steps, activity log retention controls, and a button for each command: lock and unlock, stop or delete a machine, save or remove a key, start an agent. Agents open in a Terminal window, after you choose the project folder. Custom services (`--service`, `ai-keys set <service>`), `--no-proxy` for Linux, and `vault-ssh` are only available in Terminal.

**Activity** shows running and past sessions, a timeline for each one, and every command, file edit, web request and blocked request with its time. It updates while an agent works.

**Protection** has live switches for **Network isolation** and **Live-mount guard** (see below).

- **Works with any agent that uses your keys through the proxy:** OpenCode, Claude Code, Codex and others. Nothing is installed in the VM, and an agent cannot edit the log.
- **Private:** The log is in the encrypted vault (`/Volumes/AIVault/activity`), so `vault-lock` locks it too. The page is only reachable from your Mac.
- **What the buttons cannot do:** The page can only choose from a fixed list of actions. It cannot send a command, a folder or a secret. Passphrases, keys and folders are asked for in macOS windows, and deleting a machine or a key needs your confirmation there.
- **What is stored:** commands, file paths, web addresses, blocked requests, token counts, and the files that changed in a live folder. Prompts, answers, file contents and command output are not stored. Known keys and typical secrets in commands are replaced with `[hidden]`, but this is pattern matching: a password in an unusual form can stay visible.
- **What you do not see:** With `--no-proxy` or an agent's own subscription sign-in, the AI traffic does not pass through your Mac, so you only see the session and its changed files. The list shows what the AI asked the agent to do. What a program does after it starts is not visible.
- `ai-tmp` is recorded only while the vault is unlocked.

**Choose what is kept.** Recording is on and logs are kept forever until you change it, on the **Controls** page or in Terminal:

| Command | What it does |
| :--- | :--- |
| `vault-logs` | Shows the settings and how much is stored |
| `vault-logs off` / `vault-logs on` | Stops or starts recording for new sessions. Isolation, proxy rules and Git warnings do not change |
| `vault-logs keep 7` | Keeps logs for `1`, `7` or `30` days, or `forever`. Shows first how many old logs this will delete |
| `vault-logs preview` | Lists the logs that are too old. Deletes nothing |
| `vault-logs clean` | Deletes them now |
| `vault-logs preview --all` / `vault-logs clean --all` | The same for all finished sessions. `clean --all` asks first |

- Old logs are deleted when the next `vault`, `ai-tmp` or `vault-pull` session starts while the vault is unlocked. Their age counts from the last entry. Running sessions are never deleted.
- With recording off, you cannot see later what an agent ran, which requests were blocked or which files changed.
- `export AI_VAULT_ACTIVITY=off` still turns off recording for one Terminal. Old logs are then not deleted there either.
- Deleting is not secure erasure: parts can stay on the encrypted disk or in backups of it.
- The settings are in `~/.config/ai-vault/settings.json`. If that file is damaged, nothing is recorded or deleted.

---

## Protection Switches

The **Protection** page has two switches. Both are off by default. A protection is active before the first command runs, or the session does not start. You can also switch while agents work: the live-mount guard follows at once, and a machine that was started sealed gets or loses web access within a second. That access goes through a proxy on your Mac (`HTTPS_PROXY`) and covers public internet addresses only, so `npm`, `pip`, `curl` and `git` over HTTPS work, but Git over SSH, `ping`, programs that ignore proxy settings and your local network do not. With `sudo`, use `sudo -E`, for example for `apt`. By default, every Lima VM (and `ai-tmp` when Apple `container` supports `--internal` networks) starts sealed so the switch works later without a restart. If you need a normal network in a machine, set `AI_VAULT_LIVE_SWITCH=off` in your shell before you start it; turning on isolation then needs a restart. A switch is amber while a running VM or container does not match it: still open after you turn isolation on, or still blocked after you turn it off. A button stops that machine.

| Switch | On | What you give up |
| :--- | :--- | :--- |
| **Network isolation** | The guest reaches only `ai-proxy`: AI services with a saved key, and services you allow with `--github` or `--service`. For `vault`, macOS keeps the Lima host process from opening other connections, also to SSH or file sharing on your Mac. `ai-tmp` uses a host-only network, which needs macOS 26. | `npm install`, `pip`, `git clone` and web pages in the guest. Install tools before you turn it on. |
| **Live-mount guard** | The project is checked about every second. If a file changes that can make Git run a program on your Mac, the VM or container is stopped at once. The VM also stops when its last session ends. | `git push -u`, `git config` and installing hooks in the guest also end the session. Commit and branch as usual. |

Allowed services can still carry data out, `ai-tmp` can reach programs on your Mac that listen on all interfaces, and the guard leaves a gap of about a second. For projects you do not trust, use `--copy`.

---

## Copy Mode for Untrusted Repos (`--copy` + `vault-pull`)

Live mounts let you edit files in your Mac IDE while the agent works (and `ai-vault` warns you at the end if a file changed that can make Git run a program on your Mac). For untrusted repos—or whenever you want **zero host mounts**—use **Copy Mode**:

```bash
oc --copy                           # Copy project into VM once; later runs keep guest edits
vault-pull                          # Pull changes into .vault-pull-XXXXXXXX/ and print a summary
vault-pull --apply <stage-dir>      # Apply that reviewed snapshot (keeps host-only files)
vault-pull --apply --delete <dir>   # Same, plus apply deletions listed in the preview
```

### How Copy Mode Keeps You Safe
- **Copies once, never overwrites agent work:** Re-running `vault --copy` or opening a second terminal reuses the VM's `/workspace` without wiping unpulled edits.
- **No accidental switch to live mount:** Once a VM is in copy mode, plain `vault` refuses to mount your Mac folder. Run `vault --rebind` explicitly if you want to switch to a live mount.
- **Explicit refresh with backup:** To start fresh from your Mac's files, run `vault --refresh-copy` and type `REPLACE`. The old guest workspace is archived to `/workspace-backup.XXXXXX/workspace` first.
- **Review before applying (works offline):** `vault-pull` saves a frozen snapshot (`files/` + `receipt.json`) and checks that your Mac folder hasn't changed since the copy or last apply. `vault-pull --apply <stage-dir>` verifies the snapshot wasn't altered after preview, applies it without touching the VM, and updates the host baseline.
- **Automatic exclusions:** Common secrets and build folders (`.env*`, `.ssh/`, `.aws/`, `.kube/`, `.gnupg/`, `*.tfstate`, `.git/config`, `.git/hooks/`, `*.p8`, `*.p12`, `node_modules/`, `/build/`, `/dist/`, `/DerivedData/`, `.DS_Store`, `xcuserdata/`, etc.) are skipped automatically via `config/copy-excludes`.
  - Run `vault-copy-excludes` to see exactly what will be skipped.
  - Add project-specific exclusion patterns in a `.vaultignore` file (plain patterns only—no symlinks or rsync filter directives like `!`, `+ `, or `- `). Letters match in any case, as macOS file systems do. `.vaultignore` and `.git` are never pulled back from the VM.
  - These are filename rules, not secret scanners—always check your repo before copying.

---

## Experimental: Desktop Apps via SSH (`vault-ssh`)

The Codex app and Claude Desktop can work on a remote machine over SSH. `vault-ssh` makes a copy-mode VM such a machine: the window stays on your Mac, and the agent reads, edits and runs inside the VM.

```bash
# Create the isolated copy with a normal network, and leave the VM running
AI_VAULT_LIVE_SWITCH=off vault --copy --no-proxy true
vault-ssh                      # Write the SSH host and show its name and project folder
vault-pull                     # Afterwards: review and bring the changes back
vault-ssh --remove             # Forget the SSH host
```

Add `Include ai-vault/*.config` once at the top of `~/.ssh/config`. Keep the VM running while you connect. Leave the host blocks in the file managed by `vault-ssh`. A copy in `~/.ssh/config` would survive `vault-ssh --remove` and a switch to a live mount.

- **Codex:** Open Settings > Connections > SSH, click **Add**, and select the host printed by `vault-ssh`. The connections list can be empty until you add it.
- **Claude Desktop:** Open the Code tab and choose **Add SSH connection**.

Know the difference from `vault codex` and `vault claude`:

- **The sign-in lives in the VM.** `ai-proxy` is not used, so your account token is on that machine. Codex must be installed and signed in there. Claude Desktop installs Claude Code and signs in by itself.
- **Claude Desktop opens a way back.** [Anthropic warns](https://code.claude.com/docs/en/desktop-ssh) that whoever controls the remote machine can act as you in Claude and use some tools on your computer while connected. Do not use it for code you do not trust.
- **No activity log.** These sessions are not shown in `vault-ui`.
- **No network isolation.** The app needs a VM with a normal network, so `vault-ssh` refuses a sealed one. Turn network isolation off, run `vault-stop`, and start the VM as shown above.
- A live mount is refused, and switching the VM to one removes the SSH host.
- For a macOS VM add `--os macos` to `vault`, `vault-ssh` and `vault-pull`.

---

## Giving Agents Access to GitHub & Other APIs (Without Sharing Keys)

By default, agents cannot access GitHub or third-party APIs. You can turn them on per session while keeping the real tokens on your Mac, in macOS Keychain or your password manager.

### Read-Only GitHub for One Repo
Create a [fine-grained GitHub token](https://github.com/settings/personal-access-tokens/new) scoped to **one repository** with read-only **Issues**, **Pull requests**, and **Actions** permissions:

```bash
ai-keys set github
vault --github owner/repo
```

Inside the VM, the agent gets a local URL and temporary token:
```bash
curl -s -H "Authorization: Bearer $AI_VAULT_TOKEN" "$AI_VAULT_GITHUB_URL/issues/12"
```

Only read-only issues, PRs, and Actions runs endpoints for that exact repo are allowed. Everything else returns `403` with the list of allowed routes.

### Custom HTTPS APIs (`services.json`)
Copy the included example and keep only the services you want:

```bash
mkdir -p ~/.config/ai-vault
cp config/services.example.json ~/.config/ai-vault/services.json
ai-keys set sentry
vault --service sentry --service cloudflare-dns
```

Example `~/.config/ai-vault/services.json`:
```json
{
  "sentry": {
    "url": "https://sentry.io/api/0/organizations/YOUR-ORG",
    "allow": ["GET /issues/", "GET /issues/*/"]
  }
}
```

| Field | What it sets |
| :--- | :--- |
| `url` | Fixed HTTPS base URL (include your org/project/repo so the guest can't change it) |
| `allow` | Allowed `METHOD /path` rules (`*` matches one path segment; everything else is `403`) |
| `header`, `prefix` | Auth header and prefix (defaults: `Authorization` and `Bearer `) |
| `basic_user` | Use HTTP Basic auth with this username and the key as password |
| `key_command` | Get the key from a password manager instead of Keychain (see below) |

- Both `--github` and `--service` also work with `oc`.
- Combine with `--no-proxy` (e.g., `vault --no-proxy --github owner/repo`) to leave out AI provider keys when your agent is signed in via subscription.
- **Fetch-only private Git:** See `my-repo-git` in `config/services.example.json`, then clone inside the guest with:
  ```bash
  git -c http.extraHeader="Authorization: Bearer $AI_VAULT_TOKEN" clone "$AI_VAULT_MY_REPO_GIT_URL" my-repo
  ```
- **Important guardrails:**
  - Keep `services.json` outside any project folder—`vault` and `ai-tmp` refuse to run if the project contains it or a symbolic link that leads to it, or if it has a hard link.
  - Query strings and request bodies aren't inspected (so GraphQL cannot be restricted to read-only), and the proxy protects **keys**, not response data.
  - Not supported: databases, AWS SigV4 signing, `gh` CLI, and `ai-tmp`.

### Keys from 1Password, Proton Pass or KeePassXC
Add `key_command` to a service instead of running `ai-keys set`. Your Mac runs the command when a session starts and uses what it prints as the key. The VM never sees the key or the command:

```json
{
  "sentry": {
    "url": "https://sentry.io/api/0/organizations/YOUR-ORG",
    "allow": ["GET /issues/", "GET /issues/*/"],
    "key_command": ["op", "read", "op://Dev/Sentry/token"]
  },
  "github": {
    "key_command": ["op", "read", "op://Dev/GitHub/token"]
  }
}
```

| Password manager | `key_command` |
| :--- | :--- |
| 1Password | `["op", "read", "op://Vault/Item/field"]` |
| Proton Pass | `["pass-cli", "item", "view", "pass://Vault/Item/field"]` |
| KeePassXC | `["keepassxc-cli", "show", "-s", "-a", "password", "Documents/Keys.kdbx", "Item"]` |

- **Set up first:** Install the password manager's command-line tool on your Mac, sign in, and try the command in Terminal. KeePassXC was tested with a real database. The 1Password and Proton Pass commands come from their documentation and have not been tested with a real account.
- **Asks once per service at each start:** The password manager may ask you to unlock. If the command fails, `vault` stops before touching the VM.
- **No shell:** `~`, `$HOME` and pipes don't work. Relative paths start from your home folder. The command must print only the key.
- **Runs on your Mac with your permissions:** Never point it at a program or script in a folder that a VM mounts.
- **GitHub and AI providers:** The `github` entry takes only `key_command`; you still start with `--github owner/repo`. AI provider keys still come only from Keychain.

---

## Two Agents on One Project

Want one AI agent to write code and a second model to review it inside the same isolated VM? See [docs/two-agents.md](docs/two-agents.md) for the step-by-step workflow.

---

## Experimental: macOS Project VMs (`--os macos`)

Linux is the default (`--os linux`). If you need **Xcode** or an **iOS Simulator**, you can run isolated macOS VMs inside the same encrypted vault using Lima's experimental macOS guest support.

Plan for a 32 GB+ Mac, ~300 GB of vault disk space, and at most one or two macOS VMs running at once (each VM uses 4 CPUs, 16 GB RAM, and a 120 GB disk).

### One-Time Setup
1. Unlock your vault and create the macOS base VM:
   ```bash
   vault-init-base --os macos
   ```
2. Inside the macOS guest window, install **Xcode** (run `sudo xcode-select --switch ...`, accept the license, and run `sudo xcodebuild -runFirstLaunch`), an **iOS Simulator runtime**, and your CLI tools (`codex`, `claude`, `rsync`), with their paths added to `~/.zprofile`.
   - Keep the base VM completely clean: **no iCloud logins, no API keys, no Codex/Claude sign-ins, and no Apple signing certificates.**
3. Run `vault-init-base --os macos` a second time. It checks that the tools are installed and no credentials or signing identities are present, stops the base VM, and marks it ready to clone.

### Daily macOS VM Commands
macOS project VMs always run in **isolated copy mode** (guest `~/workspace`, zero host mounts, no `--shared` or `--rebind`):

```bash
vault --os macos --no-proxy                 # Open zsh in this project's macOS VM
vault --os macos --no-proxy codex           # Launch Codex
vault --os macos --no-proxy claude          # Launch Claude Code
vault-pull --os macos                       # Pull a reviewed snapshot from guest ~/workspace
vault-pull --apply <stage-dir>              # Apply reviewed changes back to your Mac
vault --os macos --refresh-copy --no-proxy  # Archive & replace guest ~/workspace
vault-stop --os macos                       # Stop this project's macOS VM
vault-rm --os macos                         # Delete this project's macOS VM
```

- **Subscription sign-ins:** Sign into Claude/Codex only inside a project VM (never in the base) with `--no-proxy`. If Claude over SSH asks to log in again after a VM restart, unlock the guest Keychain with `security unlock-keychain`.
- **Returning built `.app` bundles:** Output locally ad-hoc signed apps under `release/` (root `build/` and `dist/` are excluded), review all changes, and verify on your Mac with `codesign --verify --deep --strict release/MyApp.app`. When replacing an existing app bundle, review the deletion list carefully and use `vault-pull --apply --delete <stage-dir>` so stale files don't break the signature.
- `vault-upgrade` automatically skips macOS VMs—update `vault-base-macos` manually when needed.

---

## Security & System Notes

- **Host loopback & LAN isolation (Lima 2.3+):** All Vault VMs enforce `networkOpts.hostLoopback: false` (VZ without `user-v2`), blocking guest access to `127.0.0.1` on your Mac via `host.lima.internal`. By default (`AI_VAULT_LIVE_SWITCH=on`), VMs also start sealed through the host web gate, which blocks your Mac's LAN IP and local network too. *(When `AI_VAULT_LIVE_SWITCH=off` is used—such as with `vault-ssh`—only host loopback is blocked, not your LAN. `ai-proxy` always works over its SSH reverse tunnel.)*
- **Upstream `rsync` 3.5.2+ required:** Copy and pull commands automatically prefer `/opt/homebrew/bin/rsync` (override via `AI_VAULT_RSYNC`) and reject macOS `openrsync` or older versions. Update with `brew upgrade rsync` (and run `unset AI_VAULT_RSYNC` if you had an older path cached).
- **Verified shutdown:** `vault-stop --all` confirms every VM actually stopped, and `vault-lock` refuses to eject `/Volumes/AIVault` if any VM fails to shut down.
- **Live mounts are for code you trust:** By default, the Git check runs when your session ends (so it cannot stop your editor or shell prompt from running Git mid-session, or a background process writing after you exit). Turn on **Live-mount guard** in `vault-ui` to stop the VM within ~1s on Git tamper and auto-stop on exit, or use `--copy` for untrusted repos.
- **Refused folders:** `/`, your home folder and everything above it, `/System`, `~/Library` (except folders inside iCloud Drive and `~/Library/CloudStorage`), credential folders such as `~/.ssh`, `~/.aws` and `~/.gnupg`, and the vault itself. Your `ai-vault` installation can only be used with `--copy`, because your shell runs its code.
- **Proxy limits:** Request bodies over 64 MB, malformed requests and more than 64 connections at once are refused.

For the full threat model, trust zones, and route allowlists, see [docs/architecture.md](docs/architecture.md) or the [online documentation](https://0xstorm1337.github.io/ai-vault/security.html).

---

## Running Tests

```bash
bash tests/verify-local.sh                 # Fast local tests (no real VMs needed)
./tests/verify.sh                          # Full test suite (includes live VM/microVM checks)
python3 tests/verify-refresh.py            # Interactive refresh test (Linux)
python3 tests/verify-refresh.py --macos    # Interactive refresh test (macOS)
```

---

## License

[MIT](LICENSE)
