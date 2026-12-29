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
entries=$(grep '^entry' <<< "$catalog")
case $(grep -c . <<< "$entries") in
  0) stop "Home Rec offers no model yet, so there is nothing to compare this file with." \
       "First add the model to \`shipped\` in HomeRec/HomeRec/Stems/ModelCatalog.swift." ;;
  1) ;;
  *) stop "Home Rec offers more than one model. It may offer one; see ShippedModelsTests." ;;
esac
IFS=$'\t' read -r _ id version address expected_bytes expected_sha256 <<< "$entries"

case $given in
  https://*)
    work=$(mktemp -d "${TMPDIR:-/tmp}/verify-model.XXXXXX") || exit 2
    trap 'rm -rf "$work"' EXIT
    file=$work/model
    echo "Downloading $given"
    curl -fL --proto =https --proto-redir =https --progress-bar -o "$file" "$given" \
      || stop "The file could not be downloaded from this address. Open the address in a browser to see why."
    ;;
  *://*) stop "The address must start with https://, or Home Rec will not use it." ;;
  *)
    file=$given
    [ -f "$file" ] || stop "There is no file at $file"
    ;;
esac

bytes=$(wc -c < "$file" | tr -d '[:space:]')
sha256=$(shasum -a 256 < "$file") && sha256=${sha256%% *}
[ -n "$bytes" ] && [ -n "$sha256" ] || stop "The file could not be read."

echo "Home Rec expects: $id, version $version"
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

echo
if [ "$same" = 0 ]; then
  echo "This is NOT the file that Home Rec expects. The app would refuse it, and nobody could set up Stems."
  echo "Upload the file that was added to the catalog. If this one is the right one, and no release has"
  echo "offered the model yet, correct its size and SHA-256 in ModelCatalog.swift instead."
  exit 1
fi
echo "This is the file that Home Rec expects."
case $given in
  "$address") echo "It is also at the address that Home Rec downloads from." ;;
  *) echo "Home Rec downloads it from $address"
     echo "This check did not look there. To be sure, run it again with that address." ;;
esac
