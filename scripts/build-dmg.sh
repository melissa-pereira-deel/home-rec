#!/usr/bin/env bash
#
# build-dmg.sh — Archive, Developer ID sign, notarize, staple, and package
# Home Rec as a distributable .dmg. (BL-030–033)
#
# Run end-to-end for the v1.0 release (2026-06-04). Requires an Apple Developer
# account, a Developer ID Application identity in your Keychain, and a stored
# notarytool profile. No secrets are embedded; everything sensitive comes from
# your environment/Keychain.
#
# Prerequisites:
#   - Xcode + command line tools
#   - create-dmg:  brew install create-dmg
#   - A Developer ID Application identity in Keychain
#   - A stored notarytool profile, created with (the password is prompted):
#       xcrun notarytool store-credentials "HomeRecNotary" \
#         --apple-id "you@example.com" --team-id "S3J47F2UXA"
#     It is checked before anything is built. To refresh a dead one, see
#     docs/distribution/notarization.md.
#
# Required environment variables:
#   TEAM_ID      Apple Developer Team ID (e.g. ABCDE12345)
#   AC_PROFILE   notarytool keychain profile name (e.g. HomeRecNotary)
# Optional: DMG_SKIP_FINDER_LAYOUT=1 for a noninteractive build.
#
# Usage:
#   TEAM_ID=ABCDE12345 AC_PROFILE=HomeRecNotary ./scripts/build-dmg.sh

set -euo pipefail

PROJECT="HomeRec/HomeRec.xcodeproj"
SCHEME="HomeRec"
BUILT_APP_NAME="HomeRec"   # what xcodebuild produces (PRODUCT_NAME / TARGET_NAME)
APP_NAME="Home Rec"        # user-facing bundle name (drives the Finder/Dock label)
CONFIG="Release"
VOL_ICON="$(pwd)/Assets/AppIcon.icns"
VERSION="$(awk -F' = ' '/MARKETING_VERSION/ {gsub(/[;\" ]/, "", $2); print $2; exit}' \
             "$PROJECT/project.pbxproj")"
: "${VERSION:=0.0.0}"
DIST_DIR="$(pwd)/dist"
ARCHIVE="$DIST_DIR/$BUILT_APP_NAME.xcarchive"
# Build-local DerivedData (BL-177). The Sparkle signing tools are resolved from
# here and nowhere else, so the binary handed the private key provably comes from
# the dependency THIS build resolved — see the signing section below. Costs a
# clean SPM resolve per release; a release build should be clean anyway.
DERIVED_DIR="$DIST_DIR/DerivedData"
EXPORT_DIR="$DIST_DIR/export"
APP="$EXPORT_DIR/$APP_NAME.app"   # after the rename below
# DMG filename is versionless (`HomeRec.dmg`) so the GitHub "releases/latest/download"
# URL pattern stays stable across releases. The version is visible inside the bundle
# (Info.plist CFBundleShortVersionString) and in the GitHub release page itself.
DMG="$DIST_DIR/HomeRec.dmg"

: "${TEAM_ID:?Set TEAM_ID to your Apple Developer Team ID}"
: "${AC_PROFILE:?Set AC_PROFILE to your stored notarytool profile name}"

# Ensure the non-iCloud staging directory (defined later) is cleaned up on exit.
NON_ICLOUD_STAGING=""
cleanup() {
  if [[ -n "$NON_ICLOUD_STAGING" && -d "$NON_ICLOUD_STAGING" ]]; then
    rm -rf "$NON_ICLOUD_STAGING"
  fi
}
trap cleanup EXIT

command -v create-dmg >/dev/null 2>&1 || {
  echo "error: create-dmg not found. Install with: brew install create-dmg" >&2
  exit 1
}

# Check the notary credential before anything slow runs (BL-181). The service
# is otherwise first reached after the archive, the export and the signing have
# all finished, so a dead profile cost a full build before it said so. `history`
# is the cheapest call that has to authenticate.
echo "==> Checking notarytool profile \"$AC_PROFILE\"…"
if ! NOTARY_CHECK="$(xcrun notarytool history --keychain-profile "$AC_PROFILE" 2>&1)"; then
  echo "error: notarytool profile \"$AC_PROFILE\" cannot sign in. Nothing has been built." >&2
  printf '%s\n' "$NOTARY_CHECK" | sed 's/^/       /' >&2
  echo "       See docs/distribution/notarization.md, \"When the notary service refuses the profile\"." >&2
  exit 1
fi

rm -rf "$DIST_DIR"
mkdir -p "$DIST_DIR"

echo "==> Archiving ($CONFIG)…"
xcodebuild archive \
  -project "$PROJECT" \
  -scheme "$SCHEME" \
  -configuration "$CONFIG" \
  -destination "generic/platform=macOS" \
  -archivePath "$ARCHIVE" \
  -derivedDataPath "$DERIVED_DIR" \
  DEVELOPMENT_TEAM="$TEAM_ID" \
  CODE_SIGN_STYLE=Manual \
  CODE_SIGN_IDENTITY="Developer ID Application" \
  OTHER_CODE_SIGN_FLAGS="--timestamp --options runtime"

echo "==> Exporting (Developer ID)…"
cat > "$DIST_DIR/ExportOptions.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key><string>developer-id</string>
  <key>teamID</key><string>$TEAM_ID</string>
  <key>signingStyle</key><string>manual</string>
</dict>
</plist>
PLIST

xcodebuild -exportArchive \
  -archivePath "$ARCHIVE" \
  -exportPath "$EXPORT_DIR" \
  -exportOptionsPlist "$DIST_DIR/ExportOptions.plist"

# The build product is "HomeRec.app" (PRODUCT_NAME), but the user-facing bundle
# should be "Home Rec.app" so Finder/Dock show "Home Rec". Renaming a bundle is
# signature-safe (the signature covers contents, not the enclosing filename).
mv "$EXPORT_DIR/$BUILT_APP_NAME.app" "$APP"

# Strip iCloud-attached extended attributes (com.apple.FinderInfo, quarantine, etc.)
# that codesign refuses to accept. Safe: Mach-O code signatures live inside the
# binary (LC_CODE_SIGNATURE), not in xattrs, so clearing xattrs preserves signing.
#
# Robust fix: copy the .app to a non-iCloud staging directory in /tmp before
# verify+notarize+DMG. iCloud Drive aggressively re-attaches FinderInfo to files
# inside its sync root within milliseconds of any modification, racing with our
# strip step. Working from /tmp eliminates the race entirely. The final DMG is
# moved back to dist/ at the end.
NON_ICLOUD_STAGING="${TMPDIR:-/tmp}/HomeRec-build-$$"
rm -rf "$NON_ICLOUD_STAGING"
mkdir -p "$NON_ICLOUD_STAGING"
echo "==> Moving .app out of iCloud to $NON_ICLOUD_STAGING …"
mv "$APP" "$NON_ICLOUD_STAGING/"
APP="$NON_ICLOUD_STAGING/$APP_NAME.app"
xattr -cr "$APP"

# Read the packaged plist directly. CFPreferences can treat paths in temporary
# directories as missing defaults domains and silently leave the appcast empty.
BUNDLE_PLIST="$APP/Contents/Info.plist"
BUILD_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$BUNDLE_PLIST")"
BUNDLE_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$BUNDLE_PLIST")"
MIN_SYSTEM_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$BUNDLE_PLIST")"
if [[ "$BUNDLE_VERSION" != "$VERSION" || ! "$BUILD_VERSION" =~ ^[0-9]+$ ||
      ! "$MIN_SYSTEM_VERSION" =~ ^[0-9]+([.][0-9]+){1,2}$ ]]; then
  echo "error: the signed app's version, build number or minimum macOS version is invalid." >&2
  exit 1
fi

# Sparkle and the fonts ask for their licences to go with every copy (BL-194).
# Sparkle's is compared with the version this build resolved, because an update
# can change it.
echo "==> Checking the licence texts…"
for name in LICENSE NOTICE; do
  if ! cmp -s "$name" "$APP/Contents/Resources/$name"; then
    echo "error: $name is missing from the app, or is not the repository's." >&2
    exit 1
  fi
done
SPARKLE_LICENSE="$DERIVED_DIR/SourcePackages/checkouts/Sparkle/LICENSE"
if ! grep -q Copyright "$SPARKLE_LICENSE" || [[ "$(<NOTICE)" != *"$(<"$SPARKLE_LICENSE")"* ]]; then
  echo "error: NOTICE does not contain the licence of the Sparkle in this build." >&2
  exit 1
fi

echo "==> Verifying signature…"
codesign --verify --deep --strict --verbose=2 "$APP"

echo "==> Notarizing the app…"
ditto -c -k --keepParent "$APP" "$DIST_DIR/$APP_NAME.zip"
xcrun notarytool submit "$DIST_DIR/$APP_NAME.zip" --keychain-profile "$AC_PROFILE" --wait
xcrun stapler staple "$APP"

echo "==> Building DMG…"
DMG_OPTIONS=(--volname "Home Rec")
if [[ -f "$VOL_ICON" ]]; then
  DMG_OPTIONS+=(--volicon "$VOL_ICON")
fi
if [[ "${DMG_SKIP_FINDER_LAYOUT:-0}" == 1 ]]; then
  DMG_OPTIONS+=(--skip-jenkins)
fi
create-dmg \
  "${DMG_OPTIONS[@]}" \
  --window-size 600 400 \
  --icon-size 100 \
  --icon "$APP_NAME.app" 175 190 \
  --app-drop-link 425 190 \
  "$DMG" \
  "$APP"

echo "==> Notarizing + stapling the DMG…"
xcrun notarytool submit "$DMG" --keychain-profile "$AC_PROFILE" --wait
xcrun stapler staple "$DMG"

echo "==> Validating Gatekeeper acceptance…"
# The DMG ticket: a stapled notarization ticket is the canonical Gatekeeper signal.
xcrun stapler validate "$DMG"
# The real-world Gatekeeper check is on the .app inside the mounted DMG. We mount,
# probe with `spctl --assess --type execute`, and detach. `spctl --type install` on
# the DMG file would look for a codesign signature on the container itself, which
# we deliberately don't add — the staple is sufficient.
MOUNT_DIR="/Volumes/Home Rec"
hdiutil attach "$DMG" -nobrowse -readonly >/dev/null
spctl --assess --type execute --verbose=2 "$MOUNT_DIR/$APP_NAME.app"
hdiutil detach "$MOUNT_DIR" >/dev/null

echo "==> Emitting SHA-256 sidecar…"
( cd "$DIST_DIR" && shasum -a 256 "$(basename "$DMG")" > "$(basename "$DMG").sha256" )

# ---------------------------------------------------------------------------
# Sparkle appcast entry (BL-034)
#
# Sparkle downloads this same notarized, stapled DMG — it contains
# "Home Rec.app", which is the name the bundle carries once installed. Feeding
# it an archive built before the rename above would install a *second*,
# differently-named copy alongside the original, because Sparkle replaces the
# bundle at its installed path rather than by identifier.
# ---------------------------------------------------------------------------
echo "==> Signing the DMG for Sparkle…"

# `sign_update` ships inside the resolved Sparkle package.
#
# ⚠️ This used to search **$HOME-wide** and take `head -1`:
#
#     find "$HOME/Library/Developer/Xcode/DerivedData" \
#       -path "*/artifacts/sparkle/Sparkle/bin/sign_update" | (take the first hit)
#
# That severed the link between the locked dependency and the binary trusted with
# the EdDSA private key. Any other project's checkout of any other Sparkle version
# could win the race, and nothing would say so. Resolve from **this build's**
# DerivedData only, and refuse to guess if there is more than one (BL-177).
#
# Deliberately no `mapfile`/`readarray` here: macOS ships bash 3.2, where they do
# not exist, and this script must not fail for the first time on release day.
if [[ -z "${SPARKLE_BIN:-}" ]]; then
  SPARKLE_FOUND="$(find "$DERIVED_DIR" \
    -path "*/artifacts/sparkle/Sparkle/bin/sign_update" -type f 2>/dev/null | sort)"
  SPARKLE_COUNT="$(printf '%s' "$SPARKLE_FOUND" | grep -c . || true)"
  if [[ "$SPARKLE_COUNT" -gt 1 ]]; then
    echo "error: $SPARKLE_COUNT copies of sign_update under $DERIVED_DIR:" >&2
    printf '%s\n' "$SPARKLE_FOUND" | sed 's/^/       /' >&2
    echo "       Refusing to guess which one signs this release. Set SPARKLE_BIN." >&2
    exit 1
  fi
  SPARKLE_BIN="$(printf '%s' "$SPARKLE_FOUND" | sed -n '1p')"
fi
[[ -x "${SPARKLE_BIN:-}" ]] || {
  echo "error: sign_update not found under $DERIVED_DIR." >&2
  echo "       The archive step should have resolved Sparkle there. If you are" >&2
  echo "       running the signing section alone, set SPARKLE_BIN explicitly." >&2
  exit 1
}
echo "    sign_update: $SPARKLE_BIN"

# --- The keypair-identity check ---------------------------------------------
# The unit suite proves SUPublicEDKey is a well-formed Ed25519 key, but it runs
# in CI where there is no Keychain, so it cannot prove the key is *ours*. This
# can, and this is the only place that can.
#
# The failure it prevents is silent and permanent: sign the appcast with private
# key A while the app ships public key B, and every copy of this release rejects
# every update forever, with the build, the signing and the launch all reporting
# success. Cheaper to fail here than to strand a release.
#
# `-p` only looks up and prints; unlike a bare `generate_keys` it never creates
# a key, so running it in a build script has no side effects.
GENERATE_KEYS="${SPARKLE_BIN%/sign_update}/generate_keys"
if [[ -x "$GENERATE_KEYS" ]]; then
  echo "==> Verifying the shipped public key matches the signing key…"
  KEYCHAIN_PUBKEY="$("$GENERATE_KEYS" -p 2>/dev/null | tr -d '[:space:]')"
  BUNDLE_PUBKEY="$(/usr/libexec/PlistBuddy -c "Print :SUPublicEDKey" "$APP/Contents/Info.plist" 2>/dev/null | tr -d '[:space:]')"
  if [[ -z "$KEYCHAIN_PUBKEY" ]]; then
    echo "error: no Sparkle private key in the login Keychain. Run generate_keys" >&2
    echo "       on this Mac, or import it with generate_keys -f." >&2
    exit 1
  fi
  if [[ "$KEYCHAIN_PUBKEY" != "$BUNDLE_PUBKEY" ]]; then
    echo "error: SUPublicEDKey in the built app does NOT match the private key" >&2
    echo "       that would sign this release. Shipping this would make every" >&2
    echo "       update fail verification, permanently, for everyone who" >&2
    echo "       installs it. Paste this into HomeRec/Info.plist:" >&2
    echo "         $KEYCHAIN_PUBKEY" >&2
    echo "       (bundle currently has: ${BUNDLE_PUBKEY:-<missing>})" >&2
    exit 1
  fi
else
  # ⚠️ This used to warn and continue. The one check that can prove the shipped
  # SUPublicEDKey matches the key about to sign this release was therefore
  # skippable by a missing file — and the failure it guards against is silent and
  # permanent. A guard that can be skipped by the absence of a file is not a
  # guard. Fail closed (BL-177).
  echo "error: generate_keys not found next to sign_update." >&2
  echo "       Expected: $GENERATE_KEYS" >&2
  echo "       Without it the shipped SUPublicEDKey cannot be checked against the" >&2
  echo "       key that would sign this release, and a mismatch strands every" >&2
  echo "       install on this version permanently. Refusing to sign." >&2
  exit 1
fi

# Reads the EdDSA private key from the login Keychain, where generate_keys put
# it. It is never written to disk and never enters this repo.
SIG_ATTRS="$("$SPARKLE_BIN" "$DMG")"

# ⚠️ Version-pinned URL, deliberately NOT the `releases/latest/download/...`
# form the website uses. An appcast entry is permanent and must keep pointing at
# the exact file its signature was computed over. Pointed at "latest", every
# past entry would silently start resolving to a newer DMG, the signature check
# would fail, and Sparkle would refuse the update with no obvious cause.
ENCLOSURE_URL="https://github.com/melissa-pereira-deel/home-rec/releases/download/v$VERSION/$(basename "$DMG")"
APPCAST_ITEM="$DIST_DIR/appcast-item-$VERSION.xml"

# Release notes, rendered inline in the update dialog rather than linked.
#
# ⚠️ This was `<sparkle:releaseNotesLink>` pointing at the GitHub release page,
# and Sparkle loads that URL in an embedded web view — so the dialog rendered
# the whole of github.com, nav bar and **Sign in** button included, instead of
# the notes (BL-168). The screen asking permission to replace an app on
# someone's disk is the last place to show a third-party sign-in prompt, and
# the carefully written CHANGELOG prose never appeared at all.
#
# Inline HTML also means the notes need no network to render.
CHANGELOG="$(pwd)/CHANGELOG.md"
RELEASE_NOTES_HTML="$(
  awk -v v="$VERSION" '$0 ~ "^## \\["v"\\]" {f=1; next} /^## \[/ {f=0} f' "$CHANGELOG" \
  | sed '/^---$/d' \
  | awk '# Convert the subset of Markdown the CHANGELOG actually uses into the HTML
# Sparkle renders inline. Deliberately small: headings, bullets, bold, code.
# Anything richer belongs in the release page, not in an update dialog.
function inline(s,   b, c) {
    while (match(s, /\*\*[^*]+\*\*/)) {
        b = substr(s, RSTART + 2, RLENGTH - 4)
        s = substr(s, 1, RSTART - 1) "<strong>" b "</strong>" substr(s, RSTART + RLENGTH)
    }
    while (match(s, /`[^`]+`/)) {
        c = substr(s, RSTART + 1, RLENGTH - 2)
        s = substr(s, 1, RSTART - 1) "<code>" c "</code>" substr(s, RSTART + RLENGTH)
    }
    return s
}
/^### / { if (inlist) { print "</ul>"; inlist = 0 } print "<h3>" inline(substr($0, 5)) "</h3>"; next }
/^- /   { if (!inlist) { print "<ul>"; inlist = 1 } print "<li>" inline(substr($0, 3)) "</li>"; next }
/^[[:space:]]*$/ { next }
        { if (inlist) { print "</ul>"; inlist = 0 } print "<p>" inline($0) "</p>" }
END     { if (inlist) print "</ul>" }'
)"

# An empty section is the failure this whole flow keeps circling: it produces an
# empty update sheet with no error, because a changelog whose newest section is
# still called Unreleased is not malformed. Fail here instead.
if [ -z "${RELEASE_NOTES_HTML//[[:space:]]/}" ]; then
  echo "error: CHANGELOG.md has no '## [$VERSION]' section, or it is empty." >&2
  echo "       Rename '## [Unreleased]' to '## [$VERSION] - $(date -u +%Y-%m-%d)' first." >&2
  exit 1
fi

case "$RELEASE_NOTES_HTML" in
  *"]]>"*)
    echo "error: release notes contain ']]>' which would terminate the CDATA block early." >&2
    exit 1
    ;;
esac


cat > "$APPCAST_ITEM" <<ITEM
    <item>
      <title>$VERSION</title>
      <pubDate>$(date -u "+%a, %d %b %Y %H:%M:%S +0000")</pubDate>
      <sparkle:version>$BUILD_VERSION</sparkle:version>
      <sparkle:shortVersionString>$VERSION</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>$MIN_SYSTEM_VERSION</sparkle:minimumSystemVersion>
      <description><![CDATA[
$RELEASE_NOTES_HTML
      ]]></description>
      <enclosure url="$ENCLOSURE_URL" $SIG_ATTRS type="application/octet-stream" />
    </item>
ITEM

echo "==> Done: $DMG (v$VERSION)"
echo "         $(awk '{print $1}' "$DMG.sha256")  sha256"
echo
echo "    Sparkle appcast entry written to:"
echo "      $APPCAST_ITEM"
echo
echo "    Order matters: publish the GitHub release for tag v$VERSION FIRST —"
echo "    the entry's URL points at it — then paste the item into <channel> in"
echo "    home-rec-site/public/appcast.xml, newest first, and deploy."
