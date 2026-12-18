#!/usr/bin/env bash
#
# Prove a built Release app carries no Debug-only developer switch.
#
#   scripts/check-release-binary.sh path/to/HomeRec.app
#
# Stem separation is dark until `StemsFeature.isShipping` flips, and Debug
# builds can turn it on early through a defaults key. That key is compiled only
# under `#if DEBUG`, so a shipped build cannot be switched on from the command
# line. A compiler flag nobody looks at is a weak promise: one stray `#if` edit
# and the Release binary reads the key again, with every test still green,
# because the whole suite runs Debug. So this looks for the key's string in
# what was actually built.
#
# The whole bundle is searched, not just the main executable, because Xcode
# splits a Debug app's code into `<name>.debug.dylib` beside a stub executable;
# a check that read only the stub would pass on a Debug build too.
#
# Exit status: 0 clean · 1 a dev switch is present · 2 usage, or the path is
# not an app with a non-empty executable (so a wrong path cannot pass).

set -uo pipefail

# The defaults keys that must exist only in Debug builds. One per line.
debug_only_keys=(
  StemsDevEnabled
)

app=${1:-}
if [ "$#" -ne 1 ] || [ ! -d "$app" ]; then
  echo "usage: $0 path/to/HomeRec.app" >&2
  exit 2
fi

plist="$app/Contents/Info.plist"
executable=$(plutil -extract CFBundleExecutable raw -o - "$plist" 2>/dev/null)
if [ -z "$executable" ] || [ ! -s "$app/Contents/MacOS/$executable" ]; then
  echo "✗ $app has no readable CFBundleExecutable; is this the built app?" >&2
  exit 2
fi

status=0
for key in "${debug_only_keys[@]}"; do
  found=$(grep -rlaF -- "$key" "$app")
  if [ -n "$found" ]; then
    echo "✗ Debug-only key \"$key\" is in the Release build:"
    printf '%s\n' "$found" | sed 's/^/    /'
    status=1
  else
    echo "✓ No \"$key\" anywhere in $(basename "$app")"
  fi
done
exit "$status"
