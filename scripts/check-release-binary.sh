#!/usr/bin/env bash
#
# Prove a built Release app carries no Debug-only developer switch.
#
#   scripts/check-release-binary.sh path/to/HomeRec.app
#
# Stem separation is dark until `StemsFeature.isShipping` flips, and Debug
# builds can turn it on early through a defaults key, and install a local model
# through two more. Those keys are compiled only under `#if DEBUG`, so a shipped
# build cannot be switched on from the command line. A compiler flag nobody
# looks at is a weak promise: one stray `#if` edit and the Release binary reads
# a key again, with every test still green, because the whole suite runs Debug.
# So this looks for the keys' strings in what was actually built.
#
# The whole bundle is searched, not just the main executable, because Xcode
# splits a Debug app's code into `<name>.debug.dylib` beside a stub executable;
# a check that read only the stub would pass on a Debug build too.
#
# Exit status: 0 clean · 1 a dev switch is present · 2 usage, a key too short
# to be searched for, a file that can't be read, or the path is not an app with
# a non-empty executable (so a wrong path cannot pass).

set -uo pipefail

# The strings that must exist only in Debug builds: the developer switches'
# defaults keys and the example model's id. One per line.
# scripts/check-docs.sh requires every `dev…DefaultsKey` in StemsFeature.swift
# to be listed here.
debug_only_keys=(
  HomeRecStemsDevEnabled
  HomeRecStemsDevArchivePath
  HomeRecStemsDevArchiveSHA256
  HomeRecStemsDevExampleMode
  home-rec-example-model
)

app=${1:-}
if [ "$#" -ne 1 ] || [ ! -d "$app" ]; then
  echo "usage: $0 path/to/HomeRec.app" >&2
  exit 2
fi

# A key of 15 UTF-8 bytes or fewer cannot be found this way. Swift keeps such
# a string inside the value itself, and under -O it is assembled from
# immediates in the instruction stream, so its bytes are never contiguous in
# the binary: the search passes even when Release reads the key. Refuse to
# run rather than report a clean build that was never really checked.
for key in "${debug_only_keys[@]}"; do
  key_bytes=$(printf '%s' "$key" | wc -c | tr -d '[:space:]')
  if [ "$key_bytes" -le 15 ]; then
    echo "✗ \"$key\" is $key_bytes bytes; a key of 15 bytes or fewer is invisible to this search under -O. Lengthen the key in the Swift source and here." >&2
    exit 2
  fi
done

plist="$app/Contents/Info.plist"
executable=$(plutil -extract CFBundleExecutable raw -o - "$plist" 2>/dev/null)
if [ -z "$executable" ] || [ ! -s "$app/Contents/MacOS/$executable" ]; then
  echo "✗ $app has no readable CFBundleExecutable; is this the built app?" >&2
  exit 2
fi

status=0
for key in "${debug_only_keys[@]}"; do
  found=$(grep -rlaF -- "$key" "$app")
  searched=$?   # 0 found, 1 not found, more when something could not be read.
  if [ -n "$found" ]; then
    echo "✗ Debug-only key \"$key\" is in the Release build:"
    printf '%s\n' "$found" | sed 's/^/    /'
    status=1
  elif [ "$searched" -ne 1 ]; then
    echo "✗ Could not search all of $(basename "$app") for \"$key\"" >&2
    [ "$status" -ne 0 ] || status=2
  else
    echo "✓ No \"$key\" anywhere in $(basename "$app")"
  fi
done
exit "$status"
