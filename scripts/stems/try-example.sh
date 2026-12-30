#!/usr/bin/env bash
#
# Try Stems with the example model: build Home Rec Debug and start it.
#
#   scripts/stems/try-example.sh [--dry-run] slow|fail|missing
#
#   slow      the pretend download takes 40 seconds, then the model is there
#   fail      it fails on the way
#   missing   its file is gone
#
# Each starts with Stems off and no model. `slow` leaves a model behind when it
# finishes, so the next one first removes that example's own folder. The others
# leave none, and without a model the app itself goes back to Off.
#
# It never quits or replaces an app: it stops if Home Rec Debug is running. It
# writes to its build folder and removes that one folder, and nothing else.
# --dry-run makes the same checks and prints what it would do.
#
# For a real model, or to choose the archive, see docs/stems-dev.md.

set -euo pipefail
unset CDPATH

id=com.mdebritto.HomeRec.debug
fail() { echo "$*" >&2; exit 1; }
usage() { echo "Usage: scripts/stems/try-example.sh [--dry-run] slow|fail|missing" >&2; exit 2; }

dry_run=
mode=
for argument in "$@"; do
  case "$argument" in
    --dry-run) dry_run=yes ;;
    slow|fail|missing) [ -z "$mode" ] || usage; mode=$argument ;;
    *) usage ;;
  esac
done
[ -n "$mode" ] || usage

# This script's own checkout, wherever it is called from.
checkout=$(cd "$(dirname "$0")/../.." && pwd -P)
project="$checkout/HomeRec/HomeRec.xcodeproj"
archive="$checkout/HomeRec/HomeRecTests/Fixtures/Stems/standin-gains.aar"
if [ ! -d "$project" ] || [ ! -f "$archive" ]; then
  fail "This copy of the Home Rec project is not complete, so nothing was started."
fi

# The Mac's own processor. `uname -m` tells the Terminal's, which is x86_64 under
# Rosetta, and an app built for that has no Stems.
if [ "$(sysctl -n hw.optional.arm64 2>/dev/null)" != 1 ]; then
  fail "Stems needs a Mac with Apple silicon, and this one has an Intel processor, so nothing was started."
fi

# --- What must be true, checked before the build and again after it -----------

stop_if_running() {
  local found
  # An empty answer means "not running" only if the question works at all.
  if ! found=$(lsappinfo find "bundleid=$id" 2>/dev/null) || [ -z "$(lsappinfo list 2>/dev/null)" ]; then
    fail "Could not find out whether Home Rec Debug is running, so nothing was started."
  fi
  [ -z "$found" ] || fail "Home Rec Debug is running: finish your recording, quit it, and run this command again."
}

[ -n "${HOME:-}" ] || fail "HOME is not set, so nothing was started."
home=$(cd "$HOME" && pwd -P)
example="$home/Library/Application Support/Home Rec Debug/Example/slow"

# Stops unless $example is this very folder, or isn't there. It holds the
# example's model and its list of waiting recordings. The recordings, and their
# stems, are in the folder the user saves to; should that be in here, stop too.
check_example() {
  local part recordings
  for part in "$home/Library" "$home/Library/Application Support" \
    "$home/Library/Application Support/Home Rec Debug" \
    "$home/Library/Application Support/Home Rec Debug/Example" "$example"; do
    [ ! -L "$part" ] || fail "$part is a link to another place, so nothing was removed or started."
  done
  [ -e "$example" ] || return 0
  if [ "$home" = / ] || [ ! -d "$example" ] || [ "$(cd "$example" && pwd -P)" != "$example" ]; then
    fail "$example is not the folder it should be, so nothing was removed or started."
  fi
  recordings=$(find "$example" \( -iname '*.wav' -o -iname '*.m4a' -o -iname '*.flac' \) -print) \
    || fail "$example could not be read, so nothing was removed or started."
  [ -z "$recordings" ] || fail "There are recordings in $example, so nothing was removed or started. Move them first."
}

stop_if_running
if [ "$mode" = slow ]; then check_example; fi

# --- The commands ---------------------------------------------------------------

# Not in the checkout: a synced Desktop adds attributes that signing refuses. One
# for each checkout.
temporary=${TMPDIR:-/tmp}
build="${temporary%/}/homerec-try-example-$(printf '%s' "$checkout" | cksum | cut -d' ' -f1)"
app="$build/Build/Products/Debug/HomeRec.app"
log="$build/try-example.log"
# The app reads a copy, or macOS would ask for access to the checkout's folder.
model="$build/example-model.aar"

# A previous run may have left outputs here. Neither the log redirection
# nor the copy should write through a link to a file outside this folder.
check_output() {
  [ ! -L "$1" ] || fail "$1 is a link to another place."
  [ -e "$1" ] || return 0
  [ -f "$1" ] || fail "$1 is not a regular file."
  [ "$(find "$1" -links 1 -print)" = "$1" ] || fail "$1 has another name or cannot be checked."
}

check_build() {
  [ ! -L "$build" ] || fail "$build is a link to another place."
  [ ! -e "$build" ] || { [ -d "$build" ] && [ -O "$build" ]; } || fail "$build is not your build folder."
  check_output "$log"
  if [ "$mode" = slow ]; then check_output "$model"; fi
}
check_build

build_command=(arch -arm64 xcodebuild build -quiet -project "$project" -scheme HomeRec -configuration Debug
  -destination "platform=macOS,arch=arm64" -onlyUsePackageVersionsFromResolvedFile
  -derivedDataPath "$build")
start_command=(open "$app" --args -HomeRecStemsDevEnabled YES -HomeRecStemsDevExampleMode "$mode")
if [ "$mode" = slow ]; then
  sha256=$(shasum -a 256 < "$archive" | cut -d' ' -f1)
  start_command+=(-HomeRecStemsDevArchivePath "$model" -HomeRecStemsDevArchiveSHA256 "$sha256")
fi

case "$mode" in
  slow) part="Start A" ;;
  fail) part="Start B" ;;
  missing) part="Start C" ;;
esac

if [ -n "$dry_run" ]; then
  would() { printf 'Would run:'; printf ' %q' "$@"; echo; }
  would "${build_command[@]}"
  if [ "$mode" = slow ]; then
    would cp "$archive" "$model"
    if [ -e "$example" ]; then would rm -rf "$example"; fi
  fi
  would "${start_command[@]}"
  exit 0
fi

# --- Doing it -------------------------------------------------------------------

echo "Building Home Rec Debug. The first time this takes a few minutes."
mkdir -p "$build"
check_build
if ! "${build_command[@]}" > "$log" 2>&1; then
  fail "The app could not be built, so nothing was removed or started. The reason is in $log"
fi
[ "$(plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist")" = "$id" ] \
  || fail "The build made another app than Home Rec Debug, so nothing was removed or started."
if [ "$mode" = slow ]; then
  check_build
  cp "$archive" "$model"
fi

# A build is long enough for someone to have started it.
stop_if_running
if [ "$mode" = slow ]; then
  check_example
  if [ -e "$example" ]; then
    echo "Removing the example model of an earlier try. Your recordings are not touched."
    rm -rf "${home:?}/Library/Application Support/Home Rec Debug/Example/slow"
  fi
fi
"${start_command[@]}"
echo "Home Rec Debug has started. Next: go on with your list, under $part."
