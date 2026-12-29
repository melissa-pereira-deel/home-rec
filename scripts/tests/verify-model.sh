#!/usr/bin/env bash
#
# Prove scripts/stems/verify-model.sh tells the pinned model file from any other.
#
#   scripts/tests/verify-model.sh
#
# In a pretend checkout, whose own small catalog pins a stand-in archive from the tests. `curl`
# is a stub that copies a local file, so nothing here uses the network. Needs no Xcode.
# Plain shell for bash 3.2 (macOS) and GNU tools (CI).

set -uo pipefail

repo=$(cd "$(dirname "$0")/../.." && pwd)
work=$(mktemp -d) || exit 2
trap 'rm -rf "${work:?}"' EXIT

passed=0
failed=0

checkout="$work/The Co./home rec"
catalog="$checkout/HomeRec/HomeRec/Stems/ModelCatalog.swift"
fixtures="$repo/HomeRec/HomeRecTests/Fixtures/Stems"
model="$fixtures/standin-gains.aar"
address="https://models.example/standin-1.0.0.aar"
mkdir -p "$checkout/scripts/stems" "$(dirname "$catalog")" "$work/bin" "$work/tmp"
cp "$repo/scripts/stems/verify-model.sh" "$repo/scripts/stems/read-catalog.pl" "$checkout/scripts/stems/"

bytes=$(wc -c < "$model" | tr -d '[:space:]')
sha256=$(shasum -a 256 < "$model" | cut -d' ' -f1)

# pin ENTRIES [WITHDRAWN]: a catalog of its own with these entries, because the app's real one
# changes when a model is added or withdrawn. That one is read by check-docs.sh.
pin() {
  printf 'struct ModelCatalog {\n    static let shipped = ModelCatalog(entries: [%s], revokedModelIDs: [%s], recommendedModelID: nil)\n}\n' \
    "$1" "${2:-}" > "$catalog"
}
entry="
        ModelEntry(
            id: \"standin\", version: \"1.0.0\", contract: ModelContract.cacSTFTHTDemucsV1, displayName: \"Stand-in\",
            url: URL(string: \"$address\")!,
            archiveBytes: $bytes, archiveSHA256: \"$sha256\", installedBytes: 9_000,
            licence: ModelLicence(statement: \"None\", url: URL(string: \"https://models.example/terms\")!, termsHash: \"1\"),
            publisher: \"Nobody\", trainingData: \"nothing\"
        ),
    "
pin "$entry"

# Delivers $SERVED, or fails as a missing file does. As the real one, it stops at a
# size limit, and fails as a stalled download does when $STALLS.
cat > "$work/bin/curl" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$CALLS"
[ -n "${SERVED:-}" ] || exit 22
out= limit=
while [ "$#" -gt 0 ]; do
  case $1 in -o) out=$2; shift ;; --max-filesize) limit=$2; shift ;; esac
  shift
done
[ -n "$out" ] || exit 64
[ -z "${STALLS:-}" ] || { head -c 100 "$SERVED" > "$out"; exit 28; }
[ -z "$limit" ] || [ "$(wc -c < "$SERVED")" -le "$limit" ] || { head -c "$limit" "$SERVED" > "$out"; exit 63; }
cp "$SERVED" "$out"
STUB
chmod +x "$work/bin/curl"

verify() {
  : > "$work/calls"
  output=$(cd "$work" && PATH="$work/bin:$PATH" TMPDIR="$work/tmp" CALLS="$work/calls" SERVED="${served:-}" STALLS="${stalls:-}" \
    bash "$checkout/scripts/stems/verify-model.sh" "$@" 2>&1)
  status=$?
}

# expect NAME EXIT HAS [HASNOT]
expect() {
  local problem=
  [ "$status" -eq "$2" ] || problem="exit $status, wanted $2"
  case "$output" in *"$3"*) ;; *) problem="${problem:+$problem; }output lacks: $3" ;; esac
  if [ -n "${4:-}" ]; then
    case "$output" in *"$4"*) problem="${problem:+$problem; }output has: $4" ;; esac
  fi
  [ -z "$(ls -A "$work/tmp")" ] || problem="${problem:+$problem; }it left a file behind"
  if [ -z "$problem" ]; then
    echo "  ok    $1"; passed=$((passed + 1))
  else
    echo "  FAIL  $1 ($problem)"; printf '%s\n' "$output" | sed 's/^/        /'; failed=$((failed + 1))
  fi
}
right="This is the file that Home Rec expects."
wrong="This is NOT the file that Home Rec expects."

echo "verify-model.sh:"

# --- files ----------------------------------------------------------------------
cp "$model" "$work/a copy.aar"
verify "a copy.aar"
expect "the pinned file passes, whatever it is called" 0 "$right" "✗"
expect "and it says which model it compared with" 0 "Home Rec expects: standin, version 1.0.0"
expect "and that the address was not looked at" 0 "Home Rec downloads it from $address"
[ ! -s "$work/calls" ] || status=99
expect "without a download" 0 "$right"

# One byte in the middle, and the size as it was.
perl -0777 -pe 'substr($_, 2000, 1) = chr(ord(substr($_, 2000, 1)) ^ 1)' "$model" > "$work/changed.aar"
[ "$(cmp -l "$model" "$work/changed.aar" | grep -c .)" -eq 1 ] || { echo "  FAIL  not one byte was changed"; exit 1; }
verify changed.aar
expect "one changed byte fails" 1 "✗ The contents are different" "$right"
expect "although the size is right" 1 "✓ The size is right: $bytes bytes"
expect "and it says what that means" 1 "$wrong The app would refuse it"

{ cat "$model"; printf x; } > "$work/longer.aar"
verify longer.aar
expect "one byte more fails, and says so" 1 "this file has $((bytes + 1)) bytes, and Home Rec expects $bytes (1 too many)" "$right"
head -c "$((bytes - 10))" "$model" > "$work/shorter.aar"
verify shorter.aar
expect "so does a file that was cut off" 1 "(10 missing)" "$right"
verify "$fixtures/standin-bands.aar"
expect "and another stand-in" 1 "$wrong" "$right"

# --- addresses ------------------------------------------------------------------
served=$model
verify "$address"
expect "the file at the app's own address passes" 0 "It is also at the address that Home Rec downloads from." "✗"
grep -qF -- "--proto =https --proto-redir =https" "$work/calls" || status=99
expect "and was asked for over https alone" 0 "$right"
verify "https://elsewhere.example/standin.aar"
expect "the same file elsewhere passes, but says where the app looks" 0 "Home Rec downloads it from $address" "It is also at"
served="$work/changed.aar"
verify "$address"
expect "one changed byte at the address fails" 1 "$wrong" "$right"
served="$work/longer.aar"
verify "$address"
expect "a file there that is too long is not downloaded to its end" 1 "✗ The size is wrong: the file at this address has more than the $bytes bytes" "$right"
expect "and that is enough to know it is another file" 1 "$wrong"
grep -qF -- "--max-filesize $bytes " "$work/calls" || status=99
expect "the limit is the size in the catalog" 1 "$wrong"
served=$model stalls=1
verify "$address"
expect "a download that stops coming is given up" 2 "The download stopped before the end" "$right"
grep -qE -- "--connect-timeout [0-9]+ --speed-limit [0-9]+ --speed-time [0-9]+ " "$work/calls" || status=99
expect "after a while without data" 2 "The download stopped before the end"
stalls=
served=
verify "$address"
expect "an address with no file can't be compared" 2 "could not be downloaded from this address" "$right"
served=$model
verify "http://models.example/standin-1.0.0.aar"
[ ! -s "$work/calls" ] || status=99
expect "one without https is not even asked" 2 "must start with https://" "$right"

# --- nothing to compare -----------------------------------------------------------
verify "$work/nothing.aar"
expect "a file that isn't there" 2 "There is no file at" "$right"
verify
expect "no file named" 2 "Usage:"
verify one two
expect "two files named" 2 "Usage:"
pin ""
verify "$model"
expect "an empty catalog has nothing to compare with" 2 "Home Rec offers no model yet" "$right"
pin "" '"standin"'
verify "$model"
expect "after the only model was withdrawn there is nothing either, and it says why" 2 \
  "Home Rec offers no model any more. Withdrawn: standin" "First add the model"
expect "and what that means for the file" 2 "Leave its file at its address"
pin "$entry" '"standin"'
verify "$model"
expect "a model that is both offered and withdrawn is withdrawn" 2 "Home Rec offers no model any more. Withdrawn: standin" "$right"
pin "$entry" '"older"'
verify "$model"
expect "another one that was withdrawn doesn't matter" 0 "$right"
pin "$entry$entry"
verify "$model"
expect "two models are not guessed between" 2 "more than one model" "$right"
pin "standIn"
verify "$model"
expect "a catalog that can't be read is not guessed at" 2 "Could not read which model Home Rec offers" "$right"

echo
echo "$passed passed, $failed failed"
[ "$failed" -eq 0 ]
