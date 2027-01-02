#!/usr/bin/env bash
# Build ai-vault.dmg, ai-vault-mac.zip and SHA256SUMS from the last commit, for a GitHub release.
# On a Mac the image is made with hdiutil, elsewhere with xorrisofs.
# Usage: packaging/build.sh <version> [folder]
# Set CODESIGN_IDENTITY to a "Developer ID Application" certificate to sign it. Notarize the result afterwards.
set -euo pipefail
version="${1:?version, for example 1.1.0}"
folder="${2:-.}"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "The version must look like 1.1.0" >&2; exit 1; }
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
mkdir -p "$folder"
folder="$(cd "$folder" && pwd)"
output="$folder/ai-vault.dmg"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
app="$work/disk/ai-vault.app/Contents"
mkdir -p "$app/MacOS" "$app/Resources/ai-vault"

commit="$(git -C "$root" rev-parse --short HEAD)"
git -C "$root" archive HEAD bin config docker iterm2 shell ui install.sh LICENSE README.md | tar x -C "$app/Resources/ai-vault"
echo "$version ($commit)" > "$app/Resources/ai-vault/VERSION"
git -C "$root" show HEAD:packaging/launcher.sh > "$app/MacOS/ai-vault"
cp "$app/Resources/ai-vault/ui/icon.icns" "$app/Resources/icon.icns"
chmod 755 "$app/MacOS/ai-vault"
python3 - "$app/Info.plist" "$version" "$commit" <<'PY'
import plistlib, sys
path, version, commit = sys.argv[1:]
with open(path, "wb") as handle:
    plistlib.dump({
        "CFBundleIdentifier": "ai-vault.app", "CFBundleName": "ai-vault", "CFBundleDisplayName": "ai-vault",
        "CFBundlePackageType": "APPL", "CFBundleInfoDictionaryVersion": "6.0", "CFBundleExecutable": "ai-vault",
        "CFBundleIconFile": "icon", "CFBundleShortVersionString": version, "CFBundleVersion": version,
        "AIVaultCommit": commit, "LSMinimumSystemVersion": "26.0", "LSUIElement": True,
        "LSArchitecturePriority": ["arm64"], "NSHighResolutionCapable": True,
    }, handle)
PY
cat > "$work/disk/Read me first.txt" <<TXT
ai-vault $version

1. Drag ai-vault into Applications.
2. Open ai-vault from Applications. This version is not notarized by Apple, so macOS blocks it the first time:
   open System Settings > Privacy & Security, scroll down, and press "Open Anyway" next to ai-vault.
   Do this only if you got this file from a source you trust.
3. Follow the setup window. You need a Mac with Apple silicon, macOS 26 and Homebrew (https://brew.sh).

To remove ai-vault: move the app to the Trash, delete the folder "Library/Application Support/ai-vault" in your
home folder, and delete the lines between ">>> ai-vault >>>" and "<<< ai-vault <<<" in ~/.zshrc.
Your encrypted vault (~/.ai-vault.sparsebundle) and your API keys in Keychain stay until you delete them.
TXT
ln -s /Applications "$work/disk/Applications"

rm -f "$output" "$folder/ai-vault-mac.zip" "$folder/SHA256SUMS"
if command -v hdiutil >/dev/null; then
  [[ -z "${CODESIGN_IDENTITY:-}" ]] ||
    codesign --force --options runtime --timestamp --sign "$CODESIGN_IDENTITY" "$work/disk/ai-vault.app"
  hdiutil create -quiet -volname ai-vault -srcfolder "$work/disk" -format UDZO "$output"
else
  xorrisofs -quiet -D -l -V ai-vault -r -dir-mode 0755 -o "$work/raw.iso" "$work/disk"
  python3 -I "$root/packaging/udif.py" "$work/raw.iso" "$output"
fi
(cd "$work/disk" && python3 -I - "$folder/ai-vault-mac.zip" <<'PY'
import os, sys, zipfile
with zipfile.ZipFile(sys.argv[1], "w", zipfile.ZIP_DEFLATED) as archive:
    for folder, _, files in sorted(os.walk("ai-vault.app")):
        for name in sorted(files):
            archive.write(os.path.join(folder, name))  # keeps the permissions
PY
)
if command -v sha256sum >/dev/null; then sum=(sha256sum); else sum=(shasum -a 256); fi
(cd "$folder" && "${sum[@]}" ai-vault.dmg ai-vault-mac.zip | tee SHA256SUMS)
