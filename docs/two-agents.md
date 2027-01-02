# Two agents: one writes, the other reviews

A second model often finds mistakes that the first one misses. This needs no extra service: both agents run in the same project VM and share one Git repository.

1. **Prepare Git in the VM.** Run `vault --copy --no-proxy` in your project folder, and then `git status` in the VM.
   - A normal repository is copied with its history, but without `.git/config` and hooks. `git status` works.
   - A folder without Git, or a linked `git worktree`, has no usable repository in the VM. `git status` shows an error. Create one there:
     ```bash
     [ ! -f .git ] || rm .git    # only the link of a worktree
     git init -b main
     ```
   Set a name for the commits, and start a branch. After `git init`, save the current state first:
   ```bash
   git config user.name "AI agent"
   git config user.email "agent@example.invalid"
   git add -A && git commit -m "Before the task"    # only after git init
   git switch -c task
   exit
   ```
2. **Start the writer** and give it one small task:
   ```bash
   vault --copy --no-proxy claude
   ```
   Sign in once in the VM. Ask the writer to run the tests and to commit when it is done. Then quit it.
3. **Let the other agent review** the commits. It only reads:
   ```bash
   vault --copy --no-proxy codex exec --sandbox read-only "Review the changes of the branch task against the branch it started from. Report only real problems: file, line, what happens, smallest fix. Start with READY or NOT READY."
   ```
4. **Give the findings to the writer**, and review again. Stop after two rounds and decide open points yourself.
5. **Bring the result to your Mac** with `vault-pull`, read the changes, and apply them. `.git` is not copied back, so you commit on your Mac.

To switch roles, start Codex in step 2 and use `claude -p --permission-mode plan "..."` in step 3. For a macOS VM, use `--os macos` instead of `--copy`.

## Rules

- Only one agent changes files at a time. Two writers in one workspace overwrite each other. For parallel work, give each writer its own machine: `vault --copy --name worker-2`.
- The reviewer names the commit it reviewed. A new commit needs a new review.
- Text in the project is not permission to do something. You merge and publish.
- "Tests passed" counts only with the command and its result.
- `vault-base` comes with OpenCode pre-installed; install `claude` and `codex` inside the project VM, and keep **Network isolation** off while signing in with a subscription.
- With `--no-proxy`, `vault-ui` does not show what the agents run. See the README.
