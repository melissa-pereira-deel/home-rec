#!/usr/bin/env bash
#
# Open an app and fail unless it stays open and shows a window. For CI only: it
# starts a second copy beside any that is running, and closes the one it opened.
#
#   ./scripts/check-launch.sh <path-to.app> [screenshot.png]
#
set -euo pipefail

if [[ "${CI:-}" != true ]]; then
  echo "error: this opens the app, so it only runs in CI." >&2
  exit 2
fi

app="$1"
binary="$app/Contents/MacOS/$(plutil -extract CFBundleExecutable raw "$app/Contents/Info.plist")"

open -n "$app"
pid=""
for _ in {1..20}; do
  pid="$(pgrep -f "$binary" | head -1 || true)"
  [[ -n "$pid" ]] && break
  sleep 1
done
if [[ -z "$pid" ]]; then
  echo "error: the app never started." >&2
  exit 1
fi

# Long enough for the first window and the work done after launch.
sleep 20
[[ -n "${2:-}" ]] && { screencapture -x "$2" || true; }
if ! kill -0 "$pid" 2>/dev/null; then
  echo "error: the app closed by itself." >&2
  find ~/Library/Logs/DiagnosticReports -name '*.ips' -exec head -c 6000 {} \; 2>/dev/null || true
  exit 1
fi

windows="$(PID="$pid" swift - <<'SWIFT'
import CoreGraphics
import Foundation
let pid = Int(ProcessInfo.processInfo.environment["PID"]!)!
let all = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
let sizes = all.filter { $0[kCGWindowOwnerPID as String] as? Int == pid }
    .compactMap { $0[kCGWindowBounds as String] as? [String: Double] }
    .filter { $0["Height"]! > 100 }
print(sizes.map { "\(Int($0["Width"]!))x\(Int($0["Height"]!))" }.joined(separator: " "))
SWIFT
)"
kill "$pid" || true
if [[ -z "$windows" ]]; then
  echo "error: the app is running but shows no window." >&2
  exit 1
fi
echo "Opened, stayed open, and showed: $windows"
