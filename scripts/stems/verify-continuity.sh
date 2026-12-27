#!/usr/bin/env bash
#
# Prove whether a take has a glitch in it.
#
# Nothing in the app reports a capture gap, so the only witness is the audio.
# Play a known tone, record it in Home Rec, then run this on the take. How to do
# the whole check, on this Mac or a borrowed one: tools/stems/python/README.md,
# "Is a take perfect while stems are separated?"
#
#   verify-continuity.sh --make-fixture out.wav [--minutes 10]
#   verify-continuity.sh --play fixture.wav [memory.log]
#   verify-continuity.sh <take> [--minutes 10]
#   verify-continuity.sh --self-test [clean_take.wav] [--full]
#
# Exit status: 0 clean, 1 glitch, 2 error, 3 the take can't answer (record it
# again), 4 an M4A take without a visible glitch, which is not proof.
#
# --play plays sound. It also writes the Mac's swap use and memory pressure to
# memory.log every 10 s, because "clean" means less on a Mac that was idle.
#
# Python 3.9 or later with numpy: $HOMEREC_PYTHON if set, else py/ beside this
# script (a kit), the repository's .claude/stems/venv, or python3.

set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)

detector="$here/detect_discontinuity.py"   # in a kit, beside this script
[ -f "$detector" ] || detector="$here/../../tools/stems/python/detect_discontinuity.py"

usage() { sed -n '3,23p' "$0" | sed 's/^# \{0,1\}//'; }

has_numpy() { "$1" -c 'import sys, numpy; sys.exit(sys.version_info < (3, 9))' >/dev/null 2>&1; }

find_python() {
  local candidate folder
  if [ -n "${HOMEREC_PYTHON:-}" ]; then
    has_numpy "$HOMEREC_PYTHON" || { echo "HOMEREC_PYTHON has no numpy, or is older than 3.9: $HOMEREC_PYTHON" >&2; return 1; }
    echo "$HOMEREC_PYTHON"
    return
  fi
  candidate="$here/py/bin/python"
  if [ -x "$candidate" ] && has_numpy "$candidate"; then echo "$candidate"; return; fi
  # Upwards, so that a worktree inside the main checkout finds the same venv.
  folder="$here"
  while [ "$folder" != / ]; do
    candidate="$folder/.claude/stems/venv/bin/python"
    if [ -x "$candidate" ] && has_numpy "$candidate"; then echo "$candidate"; return; fi
    folder=$(dirname "$folder")
  done
  candidate=$(command -v python3 || true)
  # On a Mac without the developer tools, running /usr/bin/python3 opens an installer.
  if [ "$candidate" = /usr/bin/python3 ] && ! xcode-select -p >/dev/null 2>&1; then candidate=""; fi
  if [ -n "$candidate" ] && has_numpy "$candidate"; then echo "$candidate"; return; fi
  echo "No Python with numpy on this Mac. Take the recordings to the Mac that has the repository" >&2
  echo "and run this there, or set HOMEREC_PYTHON." >&2
  return 1
}

case "${1:-}" in
  "") usage >&2; exit 2 ;;
  -h|--help) usage; exit 0 ;;
  --play)
    fixture="${2:-}"
    log="${3:-}"
    [ -f "$fixture" ] || { echo "usage: $0 --play fixture.wav [memory.log]" >&2; exit 2; }
    sampler=""
    trap '[ -z "$sampler" ] || kill "$sampler" 2>/dev/null || true' EXIT
    if [ -n "$log" ]; then
      : > "$log" || exit 2
      # Pressure is 1 (normal), 2 (warning) or 4 (critical).
      while :; do
        printf '%s pressure=%s swap: %s\n' "$(date '+%H:%M:%S')" \
          "$(sysctl -n kern.memorystatus_vm_pressure_level)" "$(sysctl -n vm.swapusage)" >> "$log"
        sleep 10
      done &
      sampler=$!
    fi
    echo "Playing $(basename "$fixture"). Don't touch the Mac until it says it has finished."
    afplay "$fixture"
    echo "Finished. Stop the recording."
    exit 0 ;;
esac

python=$(find_python) || exit 2
# The kit may be on a read-only or borrowed disk: leave no cache behind.
exec env PYTHONDONTWRITEBYTECODE=1 "$python" "$detector" "$@"
