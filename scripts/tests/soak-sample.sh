#!/usr/bin/env bash
#
# Prove what scripts/stems/soak-sample.sh prints, and that it refuses to guess.
#
#   scripts/tests/soak-sample.sh [path/to/another/soak-sample.sh]
#
# `top`, `sysctl`, `pgrep` and `sleep` are stubs, so every number is known and
# nothing waits. On a Mac, the last cases measure a real process that this
# script starts itself. Home Rec is never looked for by them, nor started.
#
# Plain shell for bash 3.2 (macOS) and GNU tools (CI).

set -uo pipefail

repo=$(cd "$(dirname "$0")/../.." && pwd)
script=${1:-$repo/scripts/stems/soak-sample.sh}
work=$(mktemp -d) || exit 2
child=
trap '[ -z "$child" ] || kill "$child" 2>/dev/null; rm -rf "${work:?}"' EXIT
mkdir -p "$work/bin"

passed=0
failed=0

# top: one line of $work/samples a call ("cpu mem"). None left: the process is gone.
cat > "$work/bin/top" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$WORK/top-calls"
line=$(sed -n 1p "$WORK/samples"); sed 1d "$WORK/samples" > "$WORK/rest"; mv "$WORK/rest" "$WORK/samples"
printf 'Processes: 1 total\n\n%%CPU MEM\n0.0  1M\nProcesses: 1 total\n\n%%CPU MEM\n'
[ "$line" != error ] || exit 1
[ -z "$line" ] || echo "$line"
STUB
cat > "$work/bin/sysctl" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  "-n vm.swapusage")
    n=$(cat "$WORK/swap-calls" 2>/dev/null || echo 0); echo $((n + 1)) > "$WORK/swap-calls"
    # As on a Mac: the decimal sign follows the language. COMMAS: whatever is asked.
    used="$((n * 100)).50M"
    [ -z "${SWAPS:-}" ] || used="$(echo "$SWAPS" | cut -d' ' -f$((n + 1))).50M"
    case "${COMMAS:-}${LC_ALL:-}" in yes*|pt_BR*) used=${used/./,} ;; esac
    [ "${SWAP:-}" = none ] || echo "total = 2048.00M  used = $used  free = 1.00M  (encrypted)" ;;
  "-n kern.memorystatus_vm_pressure_level") [ "${PRESSURE:-1}" = none ] || echo "${PRESSURE:-1}" ;;
  *) exit 64 ;;
esac
STUB
printf '#!/bin/sh\necho "$*" >> "$WORK/pgrep-calls"\n[ -n "$FOUND" ] || exit 1\nprintf "%%s\\n" $FOUND\n' > "$work/bin/pgrep"
printf '#!/bin/sh\necho "$*" >> "$WORK/sleep-calls"\n' > "$work/bin/sleep"
chmod +x "$work/bin/"*

# run "samples, one a line" arguments…: the output in $out, the status in $status.
run() {
  rm -f "$work/top-calls" "$work/swap-calls" "$work/pgrep-calls" "$work/sleep-calls"
  printf '%s' "$1" > "$work/samples"; shift
  out=$(WORK=$work PATH="$work/bin:$PATH" bash "$script" "$@" 2>&1); status=$?
}
check() { # name, condition's status
  if [ "$2" -eq 0 ]; then passed=$((passed + 1)); echo "ok    $1"
  else failed=$((failed + 1)); echo "FAIL  $1"; printf '%s\n' "$out" | sed 's/^/        /'; fi
}
says() { printf '%s\n' "$out" | tr -s ' ' | grep -qF -- "$1"; }

export FOUND=$$ PRESSURE=1
ten=$'10.0 100M\n150.5 900M\n150.5 900M\n150.5 910M\n150.5 920M\n150.5 930M\n150.5 940M\n150.5 1000M\n150.5 900M\n5.0 120M\n'

run "$ten"
check "it ends by itself when the process does" "$status"
grep -qx -- '-x HomeRec' "$work/pgrep-calls"; check "it looks for the app by its process name" $?
says "Samples 10"; check "it counts the samples" $?
says "Highest memory 1000 MB, 900 MB above the first sample"; check "it gives the highest memory" $?
says "Memory over the middle 80 % 900 to 1000 MB, 100 MB apart"; check "the middle 80 % leaves out the first and last sample" $?
says "Average CPU 121.9 %"; check "it averages the CPU" $?
says "Swap growth 900 MB"; check "it gives the growth of swap" $?
says "Highest memory pressure 1"; check "it gives the pressure" $?
[ "$(printf '%s\n' "$out" | grep -cE '^[0-9]{2}:[0-9]{2}:[0-9]{2} ')" -eq 10 ]; check "it prints a row a sample" $?
grep -q -- "-pid $$" "$work/top-calls"; check "it asks only about that process" $?

# Brazil writes 0,5. The numbers must be read all the same (this Mac's Terminal does this).
export LC_ALL=pt_BR.UTF-8
run "$ten"
says "Swap growth 900 MB" && says "Average CPU 121.9 %"; check "a region with decimal commas: the same numbers" $?
unset LC_ALL

# What can't be read is said, and is never a good result.
export COMMAS=yes
run "$ten"
says "Swap growth unknown"; check "swap that can't be read is unknown, not 0" $?
unset COMMAS
SWAP=none PRESSURE=none run "$ten"
says "Swap growth unknown" && says "Highest memory pressure unknown"; check "no answer about swap and pressure is unknown, not 0" $?

for bad in "n/a 1M" "1.0 --" "1.0 1X" "1.0 1-2M" "1.0" error; do
  run $'1.0 1M\n'"$bad"
  [ "$status" -eq 1 ] && says "Could not read CPU and memory" && ! says "Highest memory"
  check "a bad second sample ($bad) cannot produce a clean summary" $?
done
run $'0.0 512B\n12.4 1.5G+\n'
says "Highest memory 1536 MB" && says "Average CPU 6.2 %"; check "decimal and byte measurements are valid" $?

# Swap that rises and falls again: 400 MB in the middle, back to where it was.
SWAPS="100 500 100" run $'1.0 1M\n1.0 1M\n1.0 1M\n'
says "Highest swap 400 MB above the first sample"; check "it gives the highest swap, not only the last" $?

run $'1.0 2048K\n1.0 1536M+\n1.0 2G-\n'
says "Highest memory 2048 MB, 2046 MB above the first sample"; check "it reads K, M and G, with top's + and -" $?

run "$ten" --minutes 1 --every 20
says "Samples 4"; check "--minutes ends it: at 0, 20, 40 and 60 seconds" $?

run "$ten" --save "$work/a folder.txt"
[ "$(cat "$work/a folder.txt" 2>/dev/null)" = "$out" ]; check "--save keeps the same text" $?
run "$ten" --save "$work/a folder.txt"
[ "$status" -eq 2 ] && says "already there"; check "--save replaces nothing" $?

PRESSURE=4 run $'1.0 1M\n'
says "Highest memory pressure 4"; check "it sees critical pressure" $?

FOUND='' run "$ten"
[ "$status" -eq 1 ] && says "Home Rec isn't running"; check "no app: it says so" $?
FOUND="$$ 1" run "$ten"
[ "$status" -eq 1 ] && says "--pid"; check "two copies: it asks which" $?
run "" ; [ "$status" -eq 1 ] && says "No sample"; check "no sample is not a result" $?
run "$ten" --pid 4x; [ "$status" -eq 2 ]; check "a wrong --pid is refused" $?
run "$ten" --every 0; [ "$status" -eq 2 ]; check "a wrong --every is refused" $?
run "$ten" --pid; [ "$status" -eq 2 ]; check "a missing value is refused" $?
run "$ten" --help; [ "$status" -eq 0 ] && says "--minutes"; check "--help explains" $?
[ -s "$script" ] && ! grep -qE '(^|[^a-z])(sudo|powermetrics|kill|open) ' "$script"; check "it needs no password and stops or starts nothing" $?

# The real tools, on a process of known size: 300 MB, and one busy thread.
if [ "$(uname)" = Darwin ] && command -v python3 >/dev/null; then
  python3 -c '
import time
data = bytearray(300 * 1024 * 1024)
data[::4096] = b"x" * len(data[::4096])
end = time.time() + 60
while time.time() < end: pass' &
  child=$!
  sleep 2
  out=$(bash "$script" --pid "$child" --every 2 --minutes 0.1 2>&1); status=$?
  check "a real process: it ends in time" "$status"
  memory=$(printf '%s\n' "$out" | sed -n 's/^Highest memory  *\([0-9]*\) MB.*/\1/p')
  cpu=$(printf '%s\n' "$out" | sed -n 's/^Average CPU  *\([0-9]*\).*/\1/p')
  [ "${memory:-0}" -ge 295 ] && [ "${memory:-0}" -le 340 ]; check "a real process: 300 MB is read as ${memory:-nothing} MB" $?
  [ "${cpu:-0}" -ge 60 ] && [ "${cpu:-0}" -le 110 ]; check "a real process: one busy thread is read as ${cpu:-nothing} %" $?

  bash "$script" --pid "$child" --every 2 > "$work/stopped" 2>&1 &
  sampler=$!
  sleep 5
  kill -INT "$sampler" 2>/dev/null
  # A background job of a script ignores Control-C, so TERM stands in for it.
  kill -TERM "$sampler" 2>/dev/null
  wait "$sampler"; status=$?
  out=$(cat "$work/stopped")
  [ "$status" -eq 0 ] && says "Highest memory"; check "stopped by hand, it still gives the summary" $?
  kill "$child"; wait "$child" 2>/dev/null; child=
else
  echo "skip  the real process: not on a Mac"
fi

echo
echo "$passed passed, $failed failed"
[ "$failed" -eq 0 ]
