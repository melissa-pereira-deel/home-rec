#!/usr/bin/env bash
#
# Report what a Thread Sanitizer test run actually found, from its .xcresult.
#
#   scripts/tsan-report.sh TestResults.xcresult
#
# Why this exists: TSan writes its reports to the test host's stderr, which
# xcodebuild stores inside the result bundle and never prints to the console.
# For months the CI job was read from the console, so it showed no races while
# every run contained one — and a report halted the host, after which every
# unfinished Swift Testing test was marked "crashed" in 0.000 seconds. A job
# that cannot show what it found, or that it stopped early, is worse than none.
#
# Prints, and in GitHub Actions also annotates and writes to the step summary:
#   - how many tests ran, passed and failed;
#   - how many were marked crashed — the host died, so they never ran;
#   - every TSan report, de-duplicated by its SUMMARY line;
#   - why the run cannot be trusted, when it cannot.
#
# "No reports" is only worth something if the reports could have been seen, so
# a clean result has to be earned (BL-186b). All of these must hold, and each
# was checked against real bundles from Xcode 26.4, serial and parallel:
#   - the diagnostics export succeeds and holds a non-empty
#     StandardOutputAndStandardError.txt. Every test host writes one, and it is
#     never empty: the test runner's own progress lines go there;
#   - those logs account for every test in the summary, by their closing lines
#     ("Test run with N tests…", "Executed N tests"). A truncated log, or one
#     missing from the export, falls short;
#   - the bundle's launch record shows the TSan runtime injected into the host.
#     A sanitized host that finds nothing prints nothing, so its log cannot
#     tell that apart from a run without the sanitizer.
# If a toolchain bump rewords any of these, this fails loudly, not silently.
#
# Exit status: 0 clean · 1 TSan reported something · 2 the run is not
# trustworthy (any of the above, host crashed, no tests ran, or the bundle is
# unreadable). Reports that were found are still listed with status 2.
# The CI step stays advisory; the status is for the log and for local use.

set -uo pipefail
# The host's log is arbitrary bytes; in a UTF-8 locale BSD sed stops at the
# first invalid sequence and drops the rest.
export LC_ALL=C

bundle=${1:-}
if [ -z "$bundle" ]; then
  echo "usage: $0 path/to/TestResults.xcresult" >&2
  exit 2
fi

in_ci=${GITHUB_ACTIONS:-false}
work=$(mktemp -d) || exit 2
trap 'rm -rf "$work"' EXIT
: > "$work/problems.txt"
: > "$work/distinct.txt"

# problem TITLE MESSAGE — a reason this run cannot be read as clean.
problem() {
  printf '%s: %s\n' "$1" "$2" >> "$work/problems.txt"
  [ "$in_ci" = true ] && echo "::error title=$1::$2"
  return 0
}

# summary RAN CRASHED REPORTS DISTINCT — the CI job summary.
summary() {
  [ "$in_ci" = true ] && [ -n "${GITHUB_STEP_SUMMARY:-}" ] || return 0
  {
    echo "### Thread Sanitizer"
    echo
    if [ -s "$work/problems.txt" ]; then
      echo "**Not trustworthy: this run does not show that the code is free of races.**"
      echo
      sed 's/^/- /' "$work/problems.txt"
      echo
    fi
    echo "| Tests ran | Marked crashed (never ran) | TSan reports | Distinct |"
    echo "|---|---|---|---|"
    echo "| $1 | $2 | $3 | $4 |"
    if [ -s "$work/distinct.txt" ]; then
      echo
      echo '```'
      cat "$work/distinct.txt"
      echo '```'
    fi
  } >> "$GITHUB_STEP_SUMMARY"
}

# Nothing can be said about the run at all.
unreadable() {
  problem "$1" "$2"
  echo "Thread Sanitizer run: $bundle"
  echo "  NOT TRUSTWORTHY — $1: $2"
  summary "not known" "not known" "not known" "not known"
  exit 2
}

[ -d "$bundle" ] || unreadable "TSan run missing" "There is no result bundle at $bundle."

summary_json=$(xcrun xcresulttool get test-results summary --path "$bundle" 2>/dev/null) \
  || unreadable "TSan run unreadable" "xcresulttool could not read $bundle"

# passed failed skipped crashed — "crashed" is the host-abort signature: tests
# that never ran because the process hosting them died. The counts must be
# present: a summary without them is one this script does not understand.
counts=$(printf '%s' "$summary_json" | python3 -c '
import json, sys
d = json.load(sys.stdin)
crashed = sum(1 for f in d.get("testFailures", []) if "crashed with signal" in f.get("failureText", ""))
print(int(d["passedTests"]), int(d["failedTests"]), int(d["skippedTests"]), crashed)
' 2>/dev/null) \
  || unreadable "TSan summary unreadable" "The test summary in $bundle is not in the expected form."
read -r passed failed skipped crashed <<< "$counts"
ran=$((passed + failed))

if [ "$ran" -eq 0 ]; then
  problem "TSan ran no tests" "The result bundle holds no test results. Nothing was checked for races."
fi
if [ "$crashed" -gt 0 ]; then
  problem "TSan host crashed" "$crashed tests were marked crashed and never ran, so they were not checked for races. See the bundle's StandardOutputAndStandardError.txt for why the host died."
fi

exported=true
xcrun xcresulttool export diagnostics --path "$bundle" --output-path "$work/diag" > "$work/export.txt" 2>&1 \
  || exported=false

# One log per test host, and parallel testing starts several. Reports are
# colourised when TSAN_OPTIONS is set, so strip ANSI before matching; awk ends
# each file with a newline, so two logs cannot run together on one line.
logs=0
logged=0
: > "$work/stderr.txt"
if [ -d "$work/diag" ]; then
  while IFS= read -r -d '' log; do
    logs=$((logs + 1))
    sed $'s/\x1b\\[[0-9;]*m//g' "$log" | awk 1 > "$work/one.txt"
    cat "$work/one.txt" >> "$work/stderr.txt"
    # XCTest repeats its count for each enclosing suite, hence the largest one.
    finished=$(awk '
      match($0, /Test run with [0-9]+ test/) { split(substr($0, RSTART, RLENGTH), w, " "); swift += w[4] }
      /^[ \t]*Executed [0-9]+ test/ { if ($2 + 0 > xctest) xctest = $2 + 0 }
      END { print swift + xctest }
    ' "$work/one.txt")
    logged=$((logged + finished))
  done < <(find "$work/diag" -name StandardOutputAndStandardError.txt -print0)
fi

reports=$(grep -ac 'WARNING: ThreadSanitizer' "$work/stderr.txt")
grep -aE '^SUMMARY: ThreadSanitizer' "$work/stderr.txt" \
  | sed 's/^SUMMARY: ThreadSanitizer: //' | sort | uniq -c | sort -rn > "$work/distinct.txt"
distinct=$(wc -l < "$work/distinct.txt" | tr -d ' ')

if [ "$exported" = false ]; then
  problem "TSan log not exported" "xcresulttool could not export the diagnostics, so the reports in them were not read: $(head -1 "$work/export.txt")"
elif [ "$logs" -eq 0 ]; then
  problem "TSan log missing" "The exported diagnostics hold no test host log (StandardOutputAndStandardError.txt), which is where TSan writes."
elif [ ! -s "$work/stderr.txt" ]; then
  problem "TSan log empty" "The test host log is empty. A real one always holds the test runner's own output."
elif [ "$crashed" -eq 0 ] && [ "$logged" -lt $((ran + skipped)) ]; then
  # A crashed host explains its own missing lines, and is reported above.
  problem "TSan log incomplete" "The test host logs account for $logged of $((ran + skipped)) tests, so any reports from the rest are missing."
fi

# A report is its own proof that the sanitizer was on. The log is JSON on one
# line per string, where a literal \n ends each environment variable.
if [ "$reports" -eq 0 ] \
  && ! xcrun xcresulttool get log --type action --path "$bundle" 2>/dev/null > "$work/action.json"; then
  problem "TSan not confirmed" "xcresulttool could not read the launch record, so nothing shows that Thread Sanitizer was on."
elif [ "$reports" -eq 0 ] \
  && ! grep -aqE 'DYLD_INSERT_LIBRARIES=[^\\]*libclang_rt\.tsan' "$work/action.json"; then
  problem "TSan not confirmed" "The launch record does not show the Thread Sanitizer runtime in the test host. Was the run made with -enableThreadSanitizer YES?"
fi

status=0
shown_reports=$reports
shown_distinct=$distinct
[ "$reports" -gt 0 ] && status=1
if [ -s "$work/problems.txt" ]; then
  status=2
  # A bare 0 beside the reasons would still read as a clean result.
  if [ "$reports" -eq 0 ]; then
    shown_reports="not known"
    shown_distinct="not known"
  else
    shown_reports="at least $reports"
    shown_distinct="at least $distinct"
  fi
fi

echo "Thread Sanitizer run: $bundle"
echo "  tests ran:        $ran ($passed passed, $failed failed, $skipped skipped)"
echo "  host crashed:     $crashed test(s) marked crashed — never ran"
echo "  TSan reports:     $shown_reports ($shown_distinct distinct)"
if [ "$distinct" -gt 0 ]; then
  echo
  sed 's/^/    /' "$work/distinct.txt"
  echo
  echo "  Full reports (stack traces): StandardOutputAndStandardError.txt in the"
  echo "  bundle — xcrun xcresulttool export diagnostics --path <bundle> --output-path <dir>"
fi
if [ "$status" -eq 2 ]; then
  echo
  echo "  NOT TRUSTWORTHY — this run does not show that the code is free of races:"
  sed 's/^/    /' "$work/problems.txt"
fi

if [ "$in_ci" = true ]; then
  while read -r count line; do
    [ -n "$line" ] && echo "::warning title=ThreadSanitizer (${count}x)::$line"
  done < "$work/distinct.txt"
fi
summary "$ran" "$crashed" "$shown_reports" "$shown_distinct"

exit "$status"
