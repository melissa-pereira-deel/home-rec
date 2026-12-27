#!/usr/bin/env bash
#
# Prove scripts/tsan-report.sh calls a run clean only when it is (BL-186b).
#
#   scripts/tests/tsan-report.sh [path/to/another/tsan-report.sh]
#
# The report used to print "0 reports" and exit 0 when it had failed to read
# the log the reports are in. Each case here builds what xcresulttool would
# give for one kind of run, through a stub `xcrun` first on PATH, and checks
# the exit status, the console and the GitHub job summary. The fixtures copy
# the layout and wording of real bundles (Xcode 26.4). The argument runs the
# same cases against an older copy, to show which ones it got wrong.
#
# Needs no Xcode. Plain shell for bash 3.2 (macOS) and GNU tools (CI).

set -uo pipefail

repo=$(cd "$(dirname "$0")/../.." && pwd)
script=${1:-$repo/scripts/tsan-report.sh}
work=$(mktemp -d) || exit 2
trap 'rm -rf "$work"' EXIT

passed=0
failed=0

mkdir -p "$work/bin"
cat > "$work/bin/xcrun" <<'STUB'
#!/usr/bin/env bash
# Answers the three xcresulttool calls the report makes, from $FIXTURE.
case "$*" in
  "xcresulttool get test-results summary "*)
    cat "$FIXTURE/summary.json" ;;
  "xcresulttool get log --type action "*)
    cat "$FIXTURE/action.json" ;;
  "xcresulttool export diagnostics "*)
    while [ "$1" != --output-path ]; do shift; done
    [ -d "$FIXTURE/diag" ] && cp -R "$FIXTURE/diag" "$2"
    if [ -f "$FIXTURE/export-fails" ]; then
      echo "Error: could not export diagnostics" >&2
      exit 1
    fi ;;
  *) echo "unexpected xcrun call: $*" >&2; exit 64 ;;
esac
STUB
chmod +x "$work/bin/xcrun"

race='WARNING: ThreadSanitizer: data race (pid=1)
  Write of size 8 at 0x000100000000 by thread T1:
SUMMARY: ThreadSanitizer: data race Recorder.swift:10 in Recorder.stop()'

# A clean run as parallel testing leaves it: one host for the XCTest class,
# one for Swift Testing, each with its own log. Every case starts from it.
clean_run() {
  FIXTURE="$work/$1"
  export FIXTURE
  hosts="$FIXTURE/diag/0_Test_My Mac_Diagnostics/HomeRecTests-A-Iteration-1"
  xctest_log="$hosts/HomeRecTests-1/StandardOutputAndStandardError.txt"
  swift_log="$hosts/HomeRecTests-2/StandardOutputAndStandardError.txt"
  mkdir -p "$FIXTURE/run.xcresult" "$hosts/HomeRecTests-1" "$hosts/HomeRecTests-2"
  touch "$hosts/HomeRecTests-1/Session-1.log" "$hosts/HomeRecTests-2/Session-2.log"
  echo '{"passedTests": 11, "failedTests": 0, "skippedTests": 1, "testFailures": []}' > "$FIXTURE/summary.json"
  echo '{"commandDetails": "Environment variables:\nTSAN_OPTIONS=halt_on_error=0\nDYLD_INSERT_LIBRARIES=/usr/lib/libRPAC.dylib:/x/libclang_rt.tsan_osx_dynamic.dylib\nHOME=/x"}' > "$FIXTURE/action.json"
  # XCTest repeats the count for each enclosing suite.
  printf '%s\n' "Test Suite 'HomeRecTests' passed at 2026-12-27 12:35:37.087." \
    "	 Executed 2 tests, with 0 failures (0 unexpected) in 0.306 (0.307) seconds" \
    "Test Suite 'All tests' passed at 2026-12-27 12:35:37.087." \
    "	 Executed 2 tests, with 0 failures (0 unexpected) in 0.306 (0.307) seconds" > "$xctest_log"
  printf '%s\n' '* Test run started.' \
    '* Test run with 10 tests in 1 suite passed after 0.025 seconds.' > "$swift_log"
}

# expect NAME EXIT-STATUS CONSOLE-TEXT ANNOTATION-TEXT SUMMARY-ROW
# Runs the case as a person would, then as CI would. The locale is UTF-8, as on
# a Mac, because BSD sed handles stray bytes differently there.
expect() {
  local name=$1 want=$2 console=$3 annotation=$4 row=$5
  local why= out status ci ci_status table
  out=$(LC_ALL=en_US.UTF-8 PATH="$work/bin:$PATH" GITHUB_ACTIONS=false /bin/bash "$script" "$FIXTURE/run.xcresult" 2>&1)
  status=$?
  : > "$FIXTURE/step.md"
  ci=$(LC_ALL=en_US.UTF-8 PATH="$work/bin:$PATH" GITHUB_ACTIONS=true GITHUB_STEP_SUMMARY="$FIXTURE/step.md" \
    /bin/bash "$script" "$FIXTURE/run.xcresult" 2>&1)
  ci_status=$?
  table=$(cat "$FIXTURE/step.md")

  if [ "$status" != "$want" ]; then why="exit $status, wanted $want"
  elif [ "$ci_status" != "$want" ]; then why="exit $ci_status in CI, wanted $want"
  elif ! grep -qF -- "$console" <<< "$out"; then why="console lacks: $console"
  elif ! grep -qF -- "$row" <<< "$table"; then why="job summary lacks: $row"
  elif [ -n "$annotation" ] && ! grep -qF -- "$annotation" <<< "$ci"; then why="CI log lacks: $annotation"
  elif [ -z "$annotation" ] && grep -q '^::' <<< "$ci"; then why="CI log has an annotation"
  elif [ "$want" = 2 ] && ! grep -qF 'Not trustworthy' <<< "$table"; then why="job summary does not say it is not trustworthy"
  elif [ "$want" != 2 ] && grep -qF 'Not trustworthy' <<< "$table"; then why="job summary says it is not trustworthy"
  fi
  if [ -z "$why" ]; then
    printf '  ok    %s\n' "$name"
    passed=$((passed + 1))
  else
    printf '  FAIL  %s (%s)\n' "$name" "$why"
    failed=$((failed + 1))
  fi
}

unknown='| not known | not known | not known | not known |'
no_result='| 11 | 0 | not known | not known |'

clean_run clean
expect "a clean run is clean" 0 "TSan reports:     0 (0 distinct)" "" '| 11 | 0 | 0 | 0 |'

clean_run reports
printf '%s\n' "$race" "$race" >> "$swift_log"
expect "reports are counted and de-duplicated" 1 "TSan reports:     2 (1 distinct)" \
  "::warning title=ThreadSanitizer (2x)::data race Recorder.swift:10" '| 11 | 0 | 2 | 1 |'

clean_run colour
printf '\033[1m\033[31mWARNING: ThreadSanitizer: data race (pid=1)\033[1m\033[0m\nSUMMARY: ThreadSanitizer: data race A.swift:1 in a()\n' >> "$swift_log"
expect "a colourised report is counted" 1 "TSan reports:     1 (1 distinct)" \
  "::warning title=ThreadSanitizer (1x)::data race A.swift:1" '| 11 | 0 | 1 | 1 |'

clean_run bytes
{ printf 'not UTF-8: \377\376\n'; printf '%s\n' "$race"; } >> "$swift_log"
expect "a report after bytes that are not UTF-8 is counted" 1 "TSan reports:     1 (1 distinct)" \
  "::warning title=ThreadSanitizer (1x)::" '| 11 | 0 | 1 | 1 |'

clean_run export-fails
rm -rf "$FIXTURE/diag"; touch "$FIXTURE/export-fails"
expect "a failed export is not clean" 2 "NOT TRUSTWORTHY" "::error title=TSan log not exported::" "$no_result"

clean_run export-fails-late
touch "$FIXTURE/export-fails"
expect "a failed export that left files is not clean" 2 "NOT TRUSTWORTHY" "::error title=TSan log not exported::" "$no_result"

clean_run export-fails-with-report
touch "$FIXTURE/export-fails"; printf '%s\n' "$race" >> "$swift_log"
expect "a report in a failed export is still listed" 2 "data race Recorder.swift:10" \
  "::error title=TSan log not exported::" '| 11 | 0 | at least 1 | at least 1 |'

clean_run no-log
rm "$xctest_log" "$swift_log"
expect "an export with no host log is not clean" 2 "NOT TRUSTWORTHY" "::error title=TSan log missing::" "$no_result"

clean_run empty-log
: > "$xctest_log"; : > "$swift_log"
expect "an empty host log is not clean" 2 "NOT TRUSTWORTHY" "::error title=TSan log empty::" "$no_result"

clean_run one-host-missing
rm "$swift_log"
expect "an export missing one host's log is not clean" 2 "account for 2 of 12 tests" "::error title=TSan log incomplete::" "$no_result"

clean_run truncated
echo '* Test run started.' > "$swift_log"
expect "a log cut off before the run ended is not clean" 2 "account for 2 of 12 tests" "::error title=TSan log incomplete::" "$no_result"

clean_run bad-json
echo 'not json' > "$FIXTURE/summary.json"
expect "a summary that is not JSON is not clean" 2 "NOT TRUSTWORTHY" "::error title=TSan summary unreadable::" "$unknown"

clean_run other-json
echo '{"tests": 11}' > "$FIXTURE/summary.json"
expect "a summary without the counts is not clean" 2 "NOT TRUSTWORTHY" "::error title=TSan summary unreadable::" "$unknown"

clean_run no-summary
rm "$FIXTURE/summary.json"
expect "a bundle xcresulttool cannot read is not clean" 2 "NOT TRUSTWORTHY" "::error title=TSan run unreadable::" "$unknown"

clean_run no-bundle
rmdir "$FIXTURE/run.xcresult"
expect "a missing bundle is not clean" 2 "NOT TRUSTWORTHY" "::error title=TSan run missing::" "$unknown"

clean_run no-tests
echo '{"passedTests": 0, "failedTests": 0, "skippedTests": 0, "testFailures": []}' > "$FIXTURE/summary.json"
expect "a run of no tests is not clean" 2 "NOT TRUSTWORTHY" "::error title=TSan ran no tests::" '| 0 | 0 | not known | not known |'

clean_run crashed
echo '{"passedTests": 3, "failedTests": 8, "skippedTests": 0, "testFailures": [{"failureText": "HomeRec (1) crashed with signal abrt."}]}' > "$FIXTURE/summary.json"
{ echo '* Test run started.'; printf '%s\n' "$race"; } > "$swift_log"
expect "a crashed host is not clean, and its report is listed" 2 "data race Recorder.swift:10" \
  "::error title=TSan host crashed::1 tests" '| 11 | 1 | at least 1 | at least 1 |'

clean_run sanitizer-off
echo '{"commandDetails": "Environment variables:\nDYLD_INSERT_LIBRARIES=/usr/lib/libRPAC.dylib\nHOME=/x/libclang_rt.tsan"}' > "$FIXTURE/action.json"
expect "a run without the sanitizer is not clean" 2 "NOT TRUSTWORTHY" "::error title=TSan not confirmed::" "$no_result"

clean_run no-launch-record
rm "$FIXTURE/action.json"
expect "a run whose launch record cannot be read is not clean" 2 "NOT TRUSTWORTHY" "::error title=TSan not confirmed::" "$no_result"

echo
echo "$passed passed, $failed failed"
[ "$failed" -eq 0 ]
