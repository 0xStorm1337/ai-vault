# Security Policy

ai-vault is meant to keep untrusted AI agents away from your Mac. If you find a way around that, please report it privately first.

## Reporting a vulnerability

Use GitHub's private form: [Report a vulnerability](https://github.com/0xStorm1337/ai-vault/security/advisories/new).

If the form is not available, open a public issue that only asks for a private contact. Do not include any details of the problem there.

Please include:

- The ai-vault commit, and your macOS, Lima and `container` versions
- The command you ran, such as `vault`, `oc --copy` or `ai-tmp .`
- The steps to reproduce the problem, and what an agent could do with it

Test only on your own Mac, with your own accounts and keys. Remove real keys and private files from your report.

## What to report

- Code from a VM or a project folder that runs on the Mac without your approval
- An agent that reads or changes files on the Mac outside the shared project folder
- An API key from the Mac's Keychain or a password manager that reaches a VM
- A request that gets past the route allowlist in `ai-proxy`
- A guest bypassing **Network isolation** (or the sealed web gate's local-network block) or **Live-mount guard** when enabled
- An agent that changes the activity log, or controls the dashboard

## Known limits

These are documented, so they do not need a private report. Ideas for fixing them are welcome as normal issues:

- When **Network isolation** is off (the default), guests can reach public internet addresses through the web gate; when `AI_VAULT_LIVE_SWITCH=off` is used (for example with `vault-ssh`), VMs can also reach your local network. In `ai-tmp`, even with isolation on, containers can reach programs on your Mac listening on all interfaces
- A live-mounted folder can be changed by the agent. By default, Git changes are reported when the session ends; with **Live-mount guard** enabled, the VM is stopped within ~1 second (leaving a ~1 second window). Use `--copy` for untrusted repos
- Another user logged in to the same Mac can see the session's temporary proxy token

See [docs/architecture.md](docs/architecture.md) for the full threat model.

## Supported version

Only the latest commit on `main` is supported.
