#!/bin/sh
# Builds stems-spike and assembles a folder to carry to another Mac (BL-189a2).
#
#   tools/stems/StemsSpike/make-kit.sh <model.mlpackage> [kit folder]
#   tools/stems/StemsSpike/make-kit.sh --detector-only [kit folder]
#
# The kit holds the release binary, the model package (research-only weights:
# the kit must never be committed or shared beyond the measurement machine),
# a1's facts file for the hash check, and RUN.txt. Its glitch/ folder holds the
# glitch detector, its 10-minute test sound and GLITCH.txt (BL-189a4). Beside it
# is soak-sample.sh, which measures Home Rec itself (docs/manual-acceptance.md).
#
# --detector-only makes or refreshes glitch/ and soak-sample.sh alone: no build
# and no weights, so that kit may go to any Mac.
#
# Default kit folder: ~/Desktop/stems-spike-kit. Nothing is written inside the repo.
set -eu

here=$(cd "$(dirname "$0")" && pwd)
model=${1:?usage: make-kit.sh <model.mlpackage> | --detector-only [kit folder]}
kit=${2:-"$HOME/Desktop/stems-spike-kit"}

case "$model" in
    --detector-only) ;;
    *.mlpackage) [ -d "$model" ] || { echo "make-kit: no package at $model" >&2; exit 2; } ;;
    *) echo "make-kit: expected a .mlpackage, got $model" >&2; exit 2 ;;
esac
# Resolve the kit's absolute path without creating anything yet, then refuse the repo.
parent=$(dirname "$kit")
[ -d "$parent" ] || { echo "make-kit: no folder $parent" >&2; exit 2; }
kit="$(cd "$parent" && pwd)/$(basename "$kit")"
repo=$(git -C "$here" rev-parse --show-toplevel)
case "$kit/" in
    "$repo"/*) echo "make-kit: put the kit outside the repo ($repo)" >&2; exit 2 ;;
esac

# The glitch detector, first: it is quick, and it fails early without numpy.
make_glitch_folder() {
    mkdir -p "$kit/glitch"
    cp "$repo/scripts/stems/verify-continuity.sh" "$repo/tools/stems/python/detect_discontinuity.py" \
        "$repo/tools/stems/python/detect_discontinuity_selftest.py" "$kit/glitch/"
    "$repo/scripts/stems/verify-continuity.sh" --make-fixture "$kit/glitch/fixture.wav"
    cat > "$kit/glitch/GLITCH.txt" <<'EOF'
Is a take perfect while this Mac separates stems? (BL-189a4)
Why each step is there: tools/stems/python/README.md in the repository.

Allow 2 hours: ten takes of 10 minutes, each about 115 MB.

PREPARE
 1. Install Home Rec from its website and make one test recording, so its permission is granted.
    Set it to All System Audio and WAV.
 2. Audio MIDI Setup > the output in use > Format: 48,000 Hz.
 3. Turn on a Focus (Do Not Disturb). Plug in power. Quit every other app.
    Leave the volume low, but not muted, and don't change it during a take.
 4. In Terminal, cd into the kit folder (the one that holds glitch/).

ONE TAKE, always the same way
    a. Press Record in Home Rec.
    b. glitch/verify-continuity.sh --play glitch/fixture.wav a1-memory.log
    c. Leave the Mac alone until it says Finished (10 minutes), then press Stop.
    d. Rename the take: a1.wav, a2.wav, a3.wav, b1.wav ...

THE TAKES
  a1 a2 a3   Control. Nothing else running. If one of these is not CLEAN, stop:
             the setup is at fault and the other takes would mean nothing.
  b1 b2 b3   While separating without a pause. In a second Terminal window, run this
             and press Record 30 seconds after it prints "soak":
               caffeinate -i ./stems-spike run --model models/MODEL.mlpackage --only soak --soak-minutes 13 --out out-b1
             (needs the full kit, with the model)
  c1 c2 c3   While the model is compiled and loaded. Press Record, start the sound, and
             2 seconds later run in the second window:
               ./stems-spike run --model models/MODEL.mlpackage --only loads --out out-c1
  d1         Last, once: can this Mac be made to glitch at all? In the second window:
               for i in 1 2 3 4 5 6 7 8; do yes > /dev/null & done; memory_pressure -l critical
             then one take. It may well glitch; that is the point. Afterwards press
             Control-C there and run:  killall yes

THE VERDICTS
  This Mac needs nothing installed. Copy the takes and the logs to the Mac with the
  repository, and run there, for each take:
      scripts/stems/verify-continuity.sh a1.wav
  Judge a1 before going on if you can: it is the one that can void the rest.

  To judge here instead, this Mac needs Apple's command line tools and, once, the internet:
      python3 -m venv glitch/py && glitch/py/bin/pip install numpy
      glitch/verify-continuity.sh --self-test      must end with SELF-TEST PASSED
      glitch/verify-continuity.sh a1.wav
  numpy goes inside this folder, and leaves with it. On a Mac without the command line
  tools, bring the takes back instead of installing them.

AFTERWARDS
  Delete this folder and the takes from this Mac, and set the output device back.
EOF
}
make_glitch_folder
cp "$repo/scripts/stems/soak-sample.sh" "$kit/"
if [ "$model" = --detector-only ]; then
    du -sh "$kit/glitch"
    echo "Detector kit ready, no weights in it: $kit/glitch"
    exit 0
fi

mkdir -p "$kit/models"
(cd "$here" && swift build -c release)

name=$(basename "$model" .mlpackage)
cp "$here/.build/release/stems-spike" "$kit/stems-spike"
rm -rf "$kit/models/$name.mlpackage"
cp -R "$model" "$kit/models/"
sed -i '' "s|models/MODEL.mlpackage|models/$name.mlpackage|" "$kit/glitch/GLITCH.txt"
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
6. Then the glitch check, which does record (a test tone): glitch/GLITCH.txt.
EOF

du -sh "$kit"
echo "Kit ready: $kit"
