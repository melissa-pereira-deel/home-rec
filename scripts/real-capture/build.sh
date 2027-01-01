#!/bin/bash
# Builds the real capture check: build.sh <output folder> [<app sources>]
#
# The check is compiled from the app's own recording files, listed here, with the
# app target's compiler settings, for the oldest macOS the app supports. A second
# argument builds it from another copy of the sources, to see the check fail.
#
# It only builds. Running the check records the screen's sound and plays tones,
# so on a Mac somebody uses it raises a permission prompt and makes noise. It is
# meant for a CI runner (.github/workflows/ci.yml).
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
out="${1:?usage: build.sh <output folder> [<app sources>]}"
app="${2:-$here/../../HomeRec/HomeRec}"
target="$(uname -m)-apple-macos15.0"
mkdir -p "$out"

# RecordingController and everything it needs. No views, no view model, no fakes.
files=()
for name in \
  RecordingController RecordingControlling RecordingSession RecordingState RecordingDrag \
  AudioCapturing AudioFileWriting AudioRecorder ScreenCaptureAudioManager \
  AudioSource AudioSourceManager AudioCapableProcesses InputDeviceEnumerator \
  AudioSampleConverter AudioFormatNormalizer WaveformDownsampler \
  AudioFormat AudioFileEncoder AudioFileRecovery RecordingRepair RecoveredRecordingsStore WAVWriter M4AEncoder FLACEncoder \
  SaveLocationProviding SavedFileCheck DiskSpace Log
do
  files+=("$app/$name.swift")
done

# Two of these are `SWIFT_DEFAULT_ACTOR_ISOLATION` and `SWIFT_STRICT_CONCURRENCY`;
# the features are what `SWIFT_APPROACHABLE_CONCURRENCY` stands for.
xcrun swiftc -O -target "$target" -swift-version 5 \
  -default-isolation MainActor -strict-concurrency=complete \
  -enable-upcoming-feature MemberImportVisibility \
  -enable-upcoming-feature DisableOutwardActorInference \
  -enable-upcoming-feature InferSendableFromCaptures \
  -enable-upcoming-feature GlobalActorIsolatedTypesUsability \
  -enable-upcoming-feature InferIsolatedConformances \
  -enable-upcoming-feature NonisolatedNonsendingByDefault \
  -module-name HomeRecCaptureCheck \
  "${files[@]}" "$here/CaptureCheck.swift" -o "$out/CaptureCheck"

# The same player twice, as two apps: the one that is recorded and another one.
xcrun swiftc -O -target "$target" -swift-version 5 "$here/Tone.swift" -o "$out/Tone"
for name in Tone Other; do
  bundle="$out/$name.app/Contents"
  rm -rf "$out/$name.app"
  mkdir -p "$bundle/MacOS"
  cp "$out/Tone" "$bundle/MacOS/$name"
  plutil -create xml1 "$bundle/Info.plist"
  plutil -insert CFBundleIdentifier -string "com.example.homerec-$(echo "$name" | tr '[:upper:]' '[:lower:]')" "$bundle/Info.plist"
  plutil -insert CFBundleExecutable -string "$name" "$bundle/Info.plist"
  plutil -insert CFBundleName -string "$name" "$bundle/Info.plist"
  plutil -insert CFBundlePackageType -string APPL "$bundle/Info.plist"
  codesign --force --sign - "$out/$name.app"
done
rm "$out/Tone"
