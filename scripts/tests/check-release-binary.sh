#!/usr/bin/env bash
#
# Prove scripts/check-release-binary.sh finds a developer switch in a built app, and
# never calls an app clean that it couldn't read.
#
#   scripts/tests/check-release-binary.sh
#
# On pretend apps, with a stub for `plutil`, which only a Mac has. Needs no Xcode.
# Plain shell for bash 3.2 (macOS) and GNU tools (CI).

set -uo pipefail

repo=$(cd "$(dirname "$0")/../.." && pwd)
work=$(mktemp -d) || exit 2
trap 'chmod -R u+rwX "${work:?}"; rm -rf "${work:?}"' EXIT

passed=0
failed=0

mkdir "$work/bin"
printf '#!/bin/sh\necho HomeRec\n' > "$work/bin/plutil"
chmod +x "$work/bin/plutil"

# app NAME: a pretend app with nothing wrong in it.
app() {
  app="$work/$1/Home Rec.app"
  mkdir -p "$app/Contents/MacOS" "$app/Contents/Frameworks"
  printf 'code\0HomeRecSomethingElse\0code' > "$app/Contents/MacOS/HomeRec"
  printf 'code' > "$app/Contents/Frameworks/Library"
}

# expect NAME EXIT HAS [HASNOT]
expect() {
  local output status problem=
  output=$(PATH="$work/bin:$PATH" "$repo/scripts/check-release-binary.sh" "$app" 2>&1)
  status=$?
  [ "$status" -eq "$2" ] || problem="exit $status, wanted $2"
  case "$output" in *"$3"*) ;; *) problem="${problem:+$problem; }output lacks: $3" ;; esac
  if [ -n "${4:-}" ]; then
    case "$output" in *"$4"*) problem="${problem:+$problem; }output has: $4" ;; esac
  fi
  if [ -z "$problem" ]; then
    echo "  ok    $1"; passed=$((passed + 1))
  else
    echo "  FAIL  $1 ($problem)"; printf '%s\n' "$output" | sed 's/^/        /'; failed=$((failed + 1))
  fi
}

echo "check-release-binary.sh:"

app clean
expect "an app without a developer switch passes" 0 "✓ No \"HomeRecStemsDevEnabled\" anywhere" "✗"

app dirty
printf 'code\0HomeRecStemsDevEnabled\0code' > "$app/Contents/MacOS/HomeRec"
expect "one with a switch in its executable fails" 1 "✗ Debug-only key \"HomeRecStemsDevEnabled\" is in the Release build"

app dirty-library
printf 'code\0home-rec-example-model\0code' > "$app/Contents/Frameworks/Library"
expect "and so does one with it in another file" 1 "Contents/Frameworks/Library"

app unreadable
chmod 000 "$app/Contents/Frameworks/Library"
expect "one with a file that can't be read is not called clean" 2 "✗ Could not search" "✓"

app unreadable-dirty
printf 'code\0HomeRecStemsDevEnabled\0code' > "$app/Contents/MacOS/HomeRec"
chmod 000 "$app/Contents/Frameworks/Library"
expect "a switch that was found is still named then" 1 "✗ Debug-only key \"HomeRecStemsDevEnabled\" is in the Release build"

app empty
: > "$app/Contents/MacOS/HomeRec"
expect "one with an empty executable is no app" 2 "is this the built app?"

app="$work/nowhere.app"
expect "nor is a path with nothing there" 2 "usage:"

echo
echo "$passed passed, $failed failed"
[ "$failed" -eq 0 ]
