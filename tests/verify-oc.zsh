#!/bin/zsh
export AI_VAULT_LIVE_SWITCH=off AI_VAULT_SETTINGS=/nonexistent/settings.json  # not the settings of this Mac
set -eu
source "${0:A:h:h}/shell/ai-sandbox.zsh"
_ai_vault_ensure_unlocked() { print -u2 'FAIL: unexpected unlock'; exit 77; }
if oc --os unknown; then exit 1; fi
if oc --os; then exit 1; fi
if oc --os=macos; then exit 1; fi
vault() { print -r -- "$*"; }
[[ $(oc --name worker --copy run) == '--name worker --copy opencode run' ]]
[[ $(oc --os macos --name worker run) == '--os macos --name worker opencode run' ]]
print 'PASS: unsupported OS selections never reach Linux, existing oc flags preserved'
