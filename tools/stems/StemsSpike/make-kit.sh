#!/bin/sh
# Builds stems-spike and assembles a folder to carry to another Mac (BL-189a2).
#
#   tools/stems/StemsSpike/make-kit.sh <model.mlpackage> [kit folder]
#
# The kit holds the release binary, the model package (research-only weights:
# the kit must never be committed or shared beyond the measurement machine),
# a1's facts file for the hash check, and RUN.txt. Default kit folder:
# ~/Desktop/stems-spike-kit. Nothing is written inside the repo.
set -eu

here=$(cd "$(dirname "$0")" && pwd)
model=${1:?usage: make-kit.sh <model.mlpackage> [kit folder]}
kit=${2:-"$HOME/Desktop/stems-spike-kit"}

case "$model" in
    *.mlpackage) ;;
    *) echo "make-kit: expected a .mlpackage, got $model" >&2; exit 2 ;;
esac
[ -d "$model" ] || { echo "make-kit: no package at $model" >&2; exit 2; }
# Resolve the kit's absolute path without creating anything yet, then refuse the repo.
parent=$(dirname "$kit")
[ -d "$parent" ] || { echo "make-kit: no folder $parent" >&2; exit 2; }
kit="$(cd "$parent" && pwd)/$(basename "$kit")"
repo=$(git -C "$here" rev-parse --show-toplevel)
case "$kit/" in
    "$repo"/*) echo "make-kit: put the kit outside the repo ($repo)" >&2; exit 2 ;;
esac
mkdir -p "$kit/models"

(cd "$here" && swift build -c release)

name=$(basename "$model" .mlpackage)
cp "$here/.build/release/stems-spike" "$kit/stems-spike"
rm -rf "$kit/models/$name.mlpackage"
cp -R "$model" "$kit/models/"
facts="$(dirname "$model")/$name.convert.json"
[ -f "$facts" ] && cp "$facts" "$kit/models/"

cat > "$kit/RUN.txt" <<EOF
stems-spike kit (BL-189a2). Full instructions: tools/stems/StemsSpike/README.md.

1. Plug in power. Turn Low Power Mode off. Quit every other app. Keep the lid open.
2. Restart the Mac, log in, wait two minutes, open Terminal.
3. cd into this folder (drag it onto the Terminal window after typing "cd ").
4. Run:

   caffeinate -i ./stems-spike run --model models/$name.mlpackage --after-reboot | tee run.log

   It takes about an hour on an 8 GB M1 (budget 90 minutes). Don't use the Mac meanwhile.
5. Send back the folder it names at the end (a2-results/<date>-<model>-$name/)
   and run.log. They hold timings and machine facts only, no audio.
EOF

du -sh "$kit"
echo "Kit ready: $kit"
