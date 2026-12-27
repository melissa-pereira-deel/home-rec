#!/bin/bash
# Run from a reviewed checkout. Each Preview inherits the previous one's access.
set -euo pipefail
cd "$(dirname "$0")/.."

name="Home Rec Preview"
id=com.mdebritto.HomeRec.preview
dest="$HOME/Applications/$name.app"
work=$(mktemp -d "${TMPDIR:-/tmp}/HomeRecPreview.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
app="$work/Build/Products/Release/HomeRec.app"
fail() { echo "$*" >&2; exit 1; }

# Keep the Release project's production settings intact. Use the team's
# development certificate even for an optimized local build.
xcodebuild build -quiet \
    -project HomeRec/HomeRec.xcodeproj -scheme HomeRec \
    -configuration Release -destination "platform=macOS,arch=$(uname -m)" \
    -onlyUsePackageVersionsFromResolvedFile -derivedDataPath "$work" \
    ONLY_ACTIVE_ARCH=YES CODE_SIGN_STYLE=Automatic CODE_SIGN_IDENTITY="Apple Development" \
    DEVELOPMENT_TEAM="${TEAM_ID:-S3J47F2UXA}" \
    PRODUCT_BUNDLE_IDENTIFIER="$id" INFOPLIST_KEY_CFBundleDisplayName="$name"

codesign --verify --deep --strict "$app"
signature=$(codesign -dv --verbose=4 "$app" 2>&1)
grep -q '^Authority=Apple Development:' <<< "$signature" || fail "Preview requires Apple Development signing."
grep -Fxq "TeamIdentifier=${TEAM_ID:-S3J47F2UXA}" <<< "$signature" || fail "Unexpected signing team."
[[ $(plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist") == "$id" ]] || fail "Wrong Preview ID."
[[ $(plutil -extract CFBundleDisplayName raw "$app/Contents/Info.plist") == "$name" ]] || fail "Wrong Preview name."
# As CI does for its Release build: no developer switch may be in it.
scripts/check-release-binary.sh "$app"

# Check compatibility in both directions before replacing an existing copy.
if [[ -e "$dest" || -L "$dest" ]]; then
    [[ ! -L "$dest" && -d "$dest" ]] || fail "Unexpected destination: $dest"
    [[ $(plutil -extract CFBundleIdentifier raw "$dest/Contents/Info.plist") == "$id" ]] || fail "Another app occupies $dest."
    requirement() { codesign -d -r- "$1" 2>&1 | sed -n 's/^designated => //p'; }
    old=$(requirement "$dest")
    new=$(requirement "$app")
    [[ -n "$old" && -n "$new" ]] || fail "Missing signing requirement."
    codesign --verify --strict -R="$old" "$app" || fail "Preview signing identity changed."
    codesign --verify --strict -R="$new" "$dest" || fail "Installed Preview has a different identity."
fi

mkdir -p "$HOME/Applications"
# Avoid a partial bundle and never quit a process that might be recording.
xcrun swift - "$app" "$dest" "$id" <<'SWIFT'
import AppKit
let source = URL(fileURLWithPath: CommandLine.arguments[1])
let target = URL(fileURLWithPath: CommandLine.arguments[2])
let id = CommandLine.arguments[3]
guard NSRunningApplication.runningApplications(withBundleIdentifier: id).isEmpty else {
    print("Quit Home Rec Preview after saving your recording, then run this script again.")
    exit(1)
}
let fm = FileManager.default
if fm.fileExists(atPath: target.path) {
    _ = try fm.replaceItemAt(target, withItemAt: source, options: .usingNewMetadataOnly)
} else {
    try fm.moveItem(at: source, to: target)
}
SWIFT
codesign --verify --deep --strict "$dest"
echo "Installed $dest"
