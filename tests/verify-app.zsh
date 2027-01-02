#!/bin/zsh
# ai-vault.app starts this checkout's dashboard, also from a folder with special characters.
set -eu
repo=${0:A:h:h}
tmp=$(mktemp -d)  # macOS clears this folder by itself
tmp=${tmp:A}
fail() { print -u2 "FAIL: $1"; exit 1; }
checkout="$tmp/it's \$(touch oops) \"here\""
mkdir -p "$checkout/bin" "$checkout/ui"
cp "$repo/bin/ai-sandbox" "$checkout/bin"
cp "$repo/ui/icon.icns" "$checkout/ui"
print -r -- 'import os; open(os.environ["MARK"], "w").write("\n".join(os.environ.get(k, "") for k in ("AI_VAULT_VOL", "AI_VAULT_LIMA", "AI_VAULT_BUNDLE")))' > "$checkout/bin/ai-vault-ui.py"
app="$tmp/apps/ai-vault.app"
unset AI_VAULT_VOL AI_VAULT_LIMA AI_VAULT_BUNDLE
"$checkout/bin/ai-sandbox" app "$tmp/apps" >/dev/null
plutil -lint -s "$app/Contents/Info.plist"
[[ "$(plutil -extract LSArchitecturePriority.0 raw "$app/Contents/Info.plist")" == arm64 ]] || fail architecture
[[ "$(head -c4 "$app/Contents/Resources/icon.icns")" == icns ]] || fail icon
codesign --verify --strict "$app" || fail signature
run() { (cd "$tmp" && env -i HOME="$tmp" MARK="$tmp/mark" PATH=/usr/bin:/bin "$app/Contents/MacOS/ai-vault"); }
run
[[ "$(<"$tmp/mark")" == $'/Volumes/AIVault\n/Volumes/AIVault/lima\n'"$tmp/.ai-vault.sparsebundle" ]] || fail 'default volume'
chmod 444 "$app/Contents/Resources/icon.icns"
AI_VAULT_VOL="$tmp/my \$vol" AI_VAULT_LIMA="$tmp/custom lima" AI_VAULT_BUNDLE="$tmp/my 'vault'.sparsebundle" \
  "$checkout/bin/ai-sandbox" app "$tmp/apps" >/dev/null  # again, over the first
codesign --verify --strict "$app" || fail 'signature after an update'
run
[[ "$(<"$tmp/mark")" == "$tmp/my \$vol"$'\n'"$tmp/custom lima"$'\n'"$tmp/my 'vault'.sparsebundle" ]] || fail 'other vault paths'
[[ -z "$(find "$tmp" -name oops)" && "$(ls -A "$tmp/apps")" == ai-vault.app ]] || fail 'something was left behind'
# Another app with the same name stays.
plutil -replace CFBundleIdentifier -string com.example.other "$app/Contents/Info.plist"
if "$checkout/bin/ai-sandbox" app "$tmp/apps" 2>/dev/null; then fail 'replaced another app'; fi
[[ "$(plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist")" == com.example.other ]] || fail 'changed another app'
print 'PASS: the app opens the dashboard and never replaces another app'
