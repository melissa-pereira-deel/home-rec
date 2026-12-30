#!/bin/bash
# TEMPORARY, not to be merged: copies the app sources and breaks the receiver,
# so that the check can be seen failing. break.sh <kind> <output folder>
set -euo pipefail
cd "$(dirname "$0")/../.."
rm -rf "$2"; cp -R HomeRec/HomeRec "$2"
file="$2/ScreenCaptureAudioManager.swift"
case "$1" in
  unheld) # Nothing holds the receiver, and SCStream holds it only weakly.
    perl -0pi -e 's/\n        self\.receiver = receiver\n/\n/; s/\n        objc_setAssociatedObject\([^\n]*\n/\n/' "$file" ;;
  late) # The last buffer of a recording also enters the next one.
    perl -0pi -e 's/\n        audioCallback\?\(normalized\)\n/\n        if !hasSent, let late = Self.last { audioCallback?(late) }\n        hasSent = true\n        Self.last = normalized\n        audioCallback?(normalized)\n/; s/(    private let audioNormalizer = )/    private var hasSent = false\n    nonisolated(unsafe) private static var last: AVAudioPCMBuffer?\n$1/' "$file" ;;
  lossy) # One buffer in forty is dropped.
    perl -0pi -e 's/\n        audioCallback\?\(normalized\)\n/\n        count += 1\n        if count % 40 != 0 { audioCallback?(normalized) }\n/; s/(    private let audioNormalizer = )/    private var count = 0\n$1/' "$file" ;;
  wide) # One app was chosen, and the whole Mac is recorded.
    perl -0pi -e 's/including: \[app\], exceptingWindows: \[\]/excludingWindows: []/' "$file" ;;
  before) # The capture code as it was before BL-186c.
    git fetch -q --depth 1 origin main
    git show FETCH_HEAD:HomeRec/HomeRec/ScreenCaptureAudioManager.swift > "$file" ;;
esac
if git diff --no-index --stat HomeRec/HomeRec "$2"; then echo "nothing was broken"; exit 1; fi
