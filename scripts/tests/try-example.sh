#!/usr/bin/env bash
#
# Prove scripts/stems/try-example.sh says no when it should, and would remove one
# folder and nothing else.
#
#   scripts/tests/try-example.sh [path/to/another/try-example.sh]
#
# Only its --dry-run is used, in a pretend checkout with spaces in its path and
# with a pretend home folder. `lsappinfo` and `sysctl` are stubs that say what each
# case needs. Every command that could change something is a stub too, and records
# that it was called, which no case allows. So nothing is built, removed or
# started here.
#
# Needs no Xcode. Plain shell for bash 3.2 (macOS) and GNU tools (CI).

set -uo pipefail

repo=$(cd "$(dirname "$0")/../.." && pwd)
script=${1:-$repo/scripts/stems/try-example.sh}
work=$(mktemp -d) || exit 2
work=$(cd "$work" && pwd -P)
trap 'rm -rf "${work:?}"' EXIT

passed=0
failed=0

checkout="$work/The Co./home rec"
fixture=HomeRec/HomeRecTests/Fixtures/Stems/standin-gains.aar
mkdir -p "$checkout/scripts/stems" "$checkout/HomeRec/HomeRec.xcodeproj" "$checkout/$(dirname "$fixture")" \
  "$work/bin" "$work/tmp" "$work/homes"
cp "$script" "$checkout/scripts/stems/try-example.sh"
cp "$repo/$fixture" "$checkout/$fixture"
sha256=$(shasum -a 256 < "$repo/$fixture" | cut -d' ' -f1)

cat > "$work/bin/lsappinfo" <<'STUB'
#!/usr/bin/env bash
[ "${APPS:-}" != broken ] || exit 1
case "$*" in
  list) [ "${APPS:-}" = silent ] || echo '1) "Finder"' ;;
  "find bundleid=com.mdebritto.HomeRec.debug") [ "${APPS:-}" != running ] || echo 'ASN:0x0-0x1-"Home_Rec_Debug":' ;;
  *) exit 64 ;;
esac
STUB
# As on a Mac: an Intel one doesn't know the name.
cat > "$work/bin/sysctl" <<'STUB'
#!/usr/bin/env bash
[ "$*" = "-n hw.optional.arm64" ] || exit 64
[ "${CHIP:-}" != intel ] || exit 1
echo 1
STUB
# What a Terminal under Rosetta says.
printf '#!/bin/sh\necho x86_64\n' > "$work/bin/uname"
for command in arch xcodebuild open rm rmdir mv cp mkdir touch ln plutil defaults tccutil kill killall pkill osascript; do
  printf '#!/bin/sh\necho "%s $*" >> "%s"\n' "$command" "$work/called" > "$work/bin/$command"
done
chmod +x "$work/bin/"*

# new_home: an empty pretend home for the next case, and in it the paths of the
# app's data folder and the example's.
homes=0
new_home() {
  homes=$((homes + 1))
  home="$work/homes/$homes/home"
  elsewhere="$work/homes/$homes/elsewhere"
  data="$home/Library/Application Support/Home Rec Debug"
  example="$data/Example/slow"
  mkdir -p "$home/Library/Application Support" "$elsewhere"
}

contents() { (cd "$work" && find homes tmp "The Co." -print | sort); }

# try ARGUMENTS…: runs the script from another folder, as the case has set it up.
try() {
  local before
  before=$(contents)
  output=$(cd / && PATH="$work/bin:$PATH" HOME="${home_is-$home}" TMPDIR="$work/tmp/" APPS="${apps:-}" CHIP="${chip:-}" \
    bash "$checkout/scripts/stems/try-example.sh" "$@" 2>&1)
  status=$?
  changed=
  [ "$(contents)" = "$before" ] || changed="files changed"
  [ ! -s "$work/called" ] || changed="called: $(cat "$work/called")"
}

# expect NAME EXIT HAS [HASNOT]: the output has HAS and not HASNOT, and nothing
# was changed.
expect() {
  local problem=
  [ "$status" -eq "$2" ] || problem="exit $status, wanted $2"
  case "$output" in *"$3"*) ;; *) problem="${problem:+$problem; }output lacks: $3" ;; esac
  if [ -n "${4:-}" ]; then
    case "$output" in *"$4"*) problem="${problem:+$problem; }output has: $4" ;; esac
  fi
  [ -z "$changed" ] || problem="${problem:+$problem; }$changed"
  if [ -z "$problem" ]; then
    echo "  ok    $1"; passed=$((passed + 1))
  else
    echo "  FAIL  $1 ($problem)"; printf '%s\n' "$output" | sed 's/^/        /'; failed=$((failed + 1))
  fi
}
quoted() { printf ' %q' "$@"; }

echo "try-example.sh:"

# --- what it would do ---------------------------------------------------------
new_home
try --dry-run slow
build=$(printf '%s\n' "$output" | sed -n 's/^Would run: arch -arm64 xcodebuild .* -derivedDataPath //p')
app="$build/Build/Products/Debug/HomeRec.app"
expect "it builds the project of its own checkout, from any folder" 0 \
  "Would run: arch -arm64 xcodebuild build -quiet$(quoted -project "$checkout/HomeRec/HomeRec.xcodeproj" -scheme HomeRec -configuration Debug)"
expect "for Apple silicon, also from a Terminal under Rosetta" 0 "platform=macOS\\,arch=arm64 " "arch=x86_64"
expect "in a folder of its own" 0 "-derivedDataPath $work/tmp/homerec-try-example-"
expect "slow starts with the stand-in and its SHA-256" 0 \
  "Would run: open$(quoted "$app" --args -HomeRecStemsDevEnabled YES -HomeRecStemsDevExampleMode slow -HomeRecStemsDevArchivePath "$build/example-model.aar" -HomeRecStemsDevArchiveSHA256 "$sha256")"
expect "from a copy that the app may read" 0 "Would run: cp$(quoted "$checkout/$fixture" "$build/example-model.aar")"
expect "with nothing to remove, it removes nothing" 0 "Would run: open" "Would run: rm"

for mode in fail missing; do
  new_home
  mkdir -p "$data/Example/$mode" "$example"
  try --dry-run "$mode"
  expect "$mode starts in its mode, and removes nothing" 0 \
    "Would run: open$(quoted "$app" --args -HomeRecStemsDevEnabled YES -HomeRecStemsDevExampleMode "$mode")" "Would run: rm"
  expect "$mode names no archive" 0 "Would run: open" "HomeRecStemsDevArchivePath"
done

new_home
mkdir -p "$example/Models/home-rec-example-model/1" "$example/Stems" "$data/Models" "$data/Stems" "$data/Example/fail"
try slow --dry-run
output=$(printf '%s\n' "$output" | grep -v 'Would run: arch\|Would run: cp\|Would run: open')
[ "$output" = "Would run: rm -rf$(quoted "$example")" ] || status=99
expect "slow would remove the folder of an earlier slow, and nothing else" 0 "Would run: rm -rf"

# --- when it stops ------------------------------------------------------------
new_home
mkdir -p "$example"
apps=running
for mode in slow fail missing; do
  try --dry-run "$mode"
  expect "$mode stops while Home Rec Debug is running" 1 "Home Rec Debug is running" "Would run"
done
apps=broken; try --dry-run slow
expect "it stops if it can't tell" 1 "Could not find out whether Home Rec Debug is running" "Would run"
apps=silent; try --dry-run slow
expect "and if no app at all seems to run" 1 "Could not find out whether Home Rec Debug is running" "Would run"
apps=

chip=intel; try --dry-run slow
expect "it stops on an Intel Mac" 1 "Stems needs a Mac with Apple silicon" "Would run"
chip=

new_home; mkdir -p "$data/Example"; ln -s "$elsewhere" "$example"
try --dry-run slow
expect "a link in place of the folder stops it" 1 "is a link to another place" "Would run"
new_home; mkdir -p "$data" "$elsewhere/slow"; ln -s "$elsewhere" "$data/Example"
try --dry-run slow
expect "so does one in place of Example" 1 "is a link to another place" "Would run"
new_home; mkdir -p "$elsewhere/Example/slow"; ln -s "$elsewhere" "$data"
try --dry-run slow
expect "or of the data folder" 1 "is a link to another place" "Would run"
new_home; mkdir -p "$data/Example"; ln -s "$work/nowhere" "$example"
try --dry-run slow
expect "or one that leads nowhere" 1 "is a link to another place" "Would run"
new_home; mkdir -p "$data/Example"; : > "$example"
try --dry-run slow
expect "a file in its place stops it" 1 "is not the folder it should be" "Would run"
new_home; mkdir -p "$example/deep/down"; : > "$example/deep/down/My song.M4A"
try --dry-run slow
expect "a recording inside stops it" 1 "There are recordings in" "Would run"
new_home; home_is=; try --dry-run slow; unset home_is
expect "no home folder stops it" 1 "HOME is not set" "Would run"

new_home
ln -s "$elsewhere" "$build"
try --dry-run slow
expect "the build folder cannot be a link" 1 "$build is a link" "Would run"
unlink "$build"
mkdir "$build"
for file in try-example.log example-model.aar; do
  ln -s "$elsewhere/other" "$build/$file"
  try --dry-run slow
  expect "a dangling link at $file stops it" 1 "$file is a link" "Would run"
  unlink "$build/$file"
  mkdir "$build/$file"
  try --dry-run slow
  expect "a directory at $file stops it" 1 "$file is not a regular file" "Would run"
  rmdir "$build/$file"
  : > "$build/$file"
  ln "$build/$file" "$elsewhere/$file"
  try --dry-run slow
  expect "a hard link at $file stops it" 1 "$file has another name" "Would run"
  unlink "$elsewhere/$file"
done
try --dry-run slow
expect "regular outputs from an earlier build are fine" 0 "Would run: open"

new_home
try --dry-run
expect "without a mode it shows how to use it" 2 "Usage:" "Would run"
try --dry-run other
expect "another mode is not taken" 2 "Usage:" "Would run"
try --dry-run slow fail
expect "nor are two" 2 "Usage:" "Would run"
mv "$checkout/HomeRec/HomeRec.xcodeproj" "$work/tmp/away"
try --dry-run slow
expect "a checkout without the project stops it" 1 "is not complete" "Would run"
mv "$work/tmp/away" "$checkout/HomeRec/HomeRec.xcodeproj"

# --- what it must never contain -------------------------------------------------
output=$(grep -vE '^[[:space:]]*#' "$script" | grep -nwE 'defaults|tccutil|killall|pkill|kill|osascript|sudo')
status=$?
expect "it has no command that quits an app or changes a setting" 1 ""

echo
echo "$passed passed, $failed failed"
[ "$failed" -eq 0 ]
