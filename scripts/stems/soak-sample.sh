#!/usr/bin/env bash
#
# Write down how much memory and CPU Home Rec uses while it splits a recording.
#
#   soak-sample.sh [--minutes N] [--every SECONDS] [--save FILE] [--pid PROCESS]
#
# Start it just before you stop the recording, so that the first sample is the
# app at rest. It prints a row about every 10 seconds, and a summary at the end.
# It ends when you press Control-C, after --minutes, or when the app quits.
#
#   --save   also writes the text to a new file
#   --pid    the process to watch, when more than one Home Rec is running
#
# "Memory" is what Activity Monitor calls Memory. "Swap" and "pressure" are the
# whole Mac's, not only the app's: pressure is 1 (normal), 2 (warning) or
# 4 (critical). CPU is of one core, so several busy ones pass 100 %. A peak that
# comes and goes between two samples is missed. "unknown" means that macOS gave no
# answer to at least one sample, and is never a good result.
#
# It only reads. No password, nothing to install, and it starts no app.

set -uo pipefail
# Read and write numbers with a dot, whatever the Mac's region.
export LC_ALL=C

usage() { sed -n '3,20p' "$0" | sed 's/^# \{0,1\}//'; }
refuse() { echo "$*" >&2; exit 2; }

minutes=
every=10
save=
pid=
while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    --minutes|--every|--save|--pid)
      [ $# -ge 2 ] && [ -n "$2" ] || refuse "$1 needs a value. See --help."
      case "$1" in
        --minutes) minutes=$2 ;;
        --every) every=$2 ;;
        --save) save=$2 ;;
        --pid) pid=$2 ;;
      esac
      shift 2 ;;
    *) refuse "Don't know \"$1\". See --help." ;;
  esac
done
[[ $every =~ ^[0-9]{1,4}$ ]] && [ "$((10#$every))" -ge 2 ] || refuse "--every takes whole seconds, 2 or more."
[[ -z $minutes || $minutes =~ ^[0-9]{1,4}(\.[0-9]+)?$ ]] || refuse "--minutes takes a number."
[[ -z $pid || $pid =~ ^[0-9]+$ ]] || refuse "--pid takes a process number."
[ -z "$save" ] || [ ! -e "$save" ] || refuse "$save is already there. Choose another name."

# The process is called HomeRec in every build, whatever the app is called.
if [ -z "$pid" ]; then
  found=$(pgrep -x HomeRec)
  case "$(printf '%s' "$found" | grep -c .)" in
    0) echo "Home Rec isn't running." >&2; exit 1 ;;
    1) pid=$found ;;
    *) echo "More than one Home Rec is running. Quit the others, or choose one with --pid:" >&2
       printf '%s\n' "$found" >&2; exit 1 ;;
  esac
fi

if [ -n "$save" ]; then : > "$save" || exit 2; fi
say() {
  printf '%s\n' "$1"
  [ -z "$save" ] || printf '%s\n' "$1" >> "$save"
}

# sample: "cpu memory-in-MB", or nothing when the process has gone. top's first
# answer has no CPU use yet, so the second one counts.
sample() {
  top -l 2 -s 1 -stats cpu,mem -pid "$pid" 2>/dev/null | awk '
    /^Processes:/ { answer++; columns = 0; next }
    $1 == "%CPU" && $2 == "MEM" { columns = 1; next }
    answer == 2 && columns && NF {
      if (NF != 2 || $1 !~ /^[0-9]+([.][0-9]+)?$/ || $2 !~ /^[0-9]+([.][0-9]+)?[BKMG][+-]?$/) exit 1
      memory = $2; sub(/[+-]$/, "", memory)
      unit = substr(memory, length(memory)); size = memory + 0
      if (unit == "K") size /= 1024; else if (unit == "G") size *= 1024; else if (unit == "B") size /= 1048576
      printf "%s %.0f\n", $1, size
    }
    END { if (answer != 2) exit 1 }'
}
swap_used() { sysctl -n vm.swapusage | sed -n 's/.*used = \([0-9.]*\)M.*/\1/p' | cut -d. -f1; }

stopped=
trap 'stopped=yes' INT TERM
limit=0
[ -z "$minutes" ] || limit=$(awk -v m="$minutes" -v e="$every" 'BEGIN { print int(m * 60 / e) + 1 }')

say "Home Rec, process $pid, a sample about every $every seconds. Control-C ends it."
say ""
say "$(printf '%-9s %9s %8s %8s %9s' time 'memory MB' 'CPU %' 'swap MB' pressure)"
rows=
count=0
while [ -z "$stopped" ]; do
  now=$(date +%H:%M:%S)
  if ! reading=$(sample); then
    [ -z "$stopped" ] || break
    say "Could not read CPU and memory from top. This run is incomplete."
    exit 1
  fi
  read -r cpu memory <<< "$reading"
  [ -n "${memory:-}" ] && [ -z "$stopped" ] || break
  swap=$(swap_used)
  pressure=$(sysctl -n kern.memorystatus_vm_pressure_level)
  rows="$rows$cpu $memory ${swap:--} ${pressure:--}"$'\n'
  say "$(printf '%-9s %9s %8s %8s %9s' "$now" "$memory" "$cpu" "${swap:--}" "${pressure:--}")"
  count=$((count + 1))
  [ "$count" -ne "$limit" ] || break
  sleep "$((10#$every - 1))"
done

if [ "$count" -eq 0 ]; then echo "No sample: process $pid isn't there." >&2; exit 1; fi

say ""
say "$(printf '%s' "$rows" | awk '
  { cpu += $1; memory[NR] = $2; swap[NR] = $3
    if ($2 > highest) highest = $2
    if ($3 !~ /^[0-9]+$/) noswap = 1; else if (NR == 1 || $3 > mostswap) mostswap = $3
    if ($4 !~ /^[0-9]+$/) nopressure = 1; else if ($4 > pressure) pressure = $4 }
  END {
    skip = int(NR / 10); low = high = memory[skip + 1]
    for (i = skip + 1; i <= NR - skip; i++) {
      if (memory[i] < low) low = memory[i]
      if (memory[i] > high) high = memory[i]
    }
    printf "%-28s %d\n", "Samples", NR
    printf "%-28s %d MB, %d MB above the first sample\n", "Highest memory", highest, highest - memory[1]
    printf "%-28s %d to %d MB, %d MB apart\n", "Memory over the middle 80 %", low, high, high - low
    printf "%-28s %.1f %%\n", "Average CPU", cpu / NR
    if (noswap) printf "%-28s unknown\n%-28s unknown\n", "Swap growth", "Highest swap"
    else {
      printf "%-28s %d MB\n", "Swap growth", swap[NR] - swap[1]
      printf "%-28s %d MB above the first sample\n", "Highest swap", mostswap - swap[1]
    }
    if (nopressure) printf "%-28s unknown\n", "Highest memory pressure"
    else printf "%-28s %d\n", "Highest memory pressure", pressure
  }')"
