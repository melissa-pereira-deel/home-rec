#!/usr/bin/env bash
#
# Is this the model file that Home Rec expects?
#
#   scripts/stems/verify-model.sh https://address/of/the/model.aar
#   scripts/stems/verify-model.sh path/to/the/model.aar
#
# Compares a file's size and SHA-256 with the model pinned in ModelCatalog.swift,
# as the app does after a download. With an address it downloads the file first, as
# anyone could, into a temporary folder that it removes again. It changes nothing.
#
# Run it on the file before it is uploaded, on its address after, and on its
# address again just before the release (docs/distribution/releasing.md).
#
# Exit status: 0 the same file, 1 another file, 2 it could not be compared.
#
# Plain shell for macOS and Linux, like the other checks.

set -uo pipefail

stop() { printf '✗ %s\n' "$1" >&2; [ "$#" -lt 2 ] || printf '  %s\n' "${@:2}" >&2; exit 2; }

if [ "$#" -ne 1 ] || [ -z "$1" ]; then
  echo "Usage: $0 https://address/of/the/model.aar" >&2
  echo "       $0 path/to/the/model.aar" >&2
  exit 2
fi
given=$1
root=$(cd "$(dirname "$0")/../.." && pwd) || exit 2

# The expected values are the app's own, never a copy of them.
catalog=$(perl "$root/scripts/stems/read-catalog.pl" "$root/HomeRec/HomeRec/Stems/ModelCatalog.swift" 2>&1) \
  || stop "Could not read which model Home Rec offers: $catalog"
withdrawn=$(grep '^withdrawn' <<< "$catalog" | cut -f2)
# The app doesn't offer a withdrawn model, even if its entry is still there.
entries=$(awk -F '\t' '$1 == "withdrawn" { gone[$2] = 1 } $1 == "entry" { line[$2] = line[$2] $0 "\n" }
  END { for (id in line) if (!gone[id]) printf "%s", line[id] }' <<< "$catalog")
case $(grep -c . <<< "$entries") in
  0) [ -z "$withdrawn" ] || stop "Home Rec offers no model any more. Withdrawn: $(paste -sd , - <<< "$withdrawn" | sed 's/,/, /g')" \
       "Leave its file at its address: people who have not updated Home Rec still ask for it." \
       "To check that file, run this in a checkout of the last release that offered it."
     stop "Home Rec offers no model yet, so there is nothing to compare this file with." \
       "First add the model to \`shipped\` in HomeRec/HomeRec/Stems/ModelCatalog.swift." ;;
  1) ;;
  *) stop "Home Rec offers more than one model. It may offer one; see ShippedModelsTests." ;;
esac
IFS=$'\t' read -r _ id version address expected_bytes expected_sha256 <<< "$entries"

too_long=
case $given in
  https://*)
    work=$(mktemp -d "${TMPDIR:-/tmp}/verify-model.XXXXXX") || exit 2
    trap 'rm -rf "$work"' EXIT
    file=$work/model
    echo "Downloading $given"
    # No more than the app would take, and not for ever if nothing comes.
    curl -fL --proto =https --proto-redir =https --max-filesize "$expected_bytes" \
      --connect-timeout 30 --speed-limit 1000 --speed-time 30 --progress-bar -o "$file" "$given"
    case $? in
      0) ;;
      28) stop "The download stopped before the end, or never started. Try again in a while." ;;
      63) too_long=1 ;;
      *) stop "The file could not be downloaded from this address. Open the address in a browser to see why." ;;
    esac
    ;;
  *://*) stop "The address must start with https://, or Home Rec will not use it." ;;
  *)
    file=$given
    [ -f "$file" ] || stop "There is no file at $file"
    ;;
esac

refuse() {
  echo
  echo "This is NOT the file that Home Rec expects. The app would refuse it, and nobody could set up Stems."
  echo "Upload the file that was added to the catalog. If this one is the right one, and no release has"
  echo "offered the model yet, correct its size and SHA-256 in ModelCatalog.swift instead."
  exit 1
}

echo "Home Rec expects: $id, version $version"
if [ -n "$too_long" ]; then
  echo "✗ The size is wrong: the file at this address has more than the $expected_bytes bytes that Home Rec expects"
  refuse
fi
bytes=$(wc -c < "$file" | tr -d '[:space:]')
sha256=$(shasum -a 256 < "$file") && sha256=${sha256%% *}
[ -n "$bytes" ] && [ -n "$sha256" ] || stop "The file could not be read."

same=1
if [ "$bytes" = "$expected_bytes" ]; then
  echo "✓ The size is right: $bytes bytes"
else
  same=0
  if [ "$bytes" -gt "$expected_bytes" ]; then
    difference="$((bytes - expected_bytes)) too many"
  else
    difference="$((expected_bytes - bytes)) missing"
  fi
  echo "✗ The size is wrong: this file has $bytes bytes, and Home Rec expects $expected_bytes ($difference)"
fi
if [ "$sha256" = "$expected_sha256" ]; then
  echo "✓ The contents are right (SHA-256 $sha256)"
else
  same=0
  echo "✗ The contents are different. Every file has a fingerprint (SHA-256), and these two don't match:"
  echo "    this file:        $sha256"
  echo "    Home Rec expects: $expected_sha256"
fi

[ "$same" = 1 ] || refuse
echo
echo "This is the file that Home Rec expects."
case $given in
  "$address") echo "It is also at the address that Home Rec downloads from." ;;
  *) echo "Home Rec downloads it from $address"
     echo "This check did not look there. To be sure, run it again with that address." ;;
esac
