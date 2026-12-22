#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
# SPDX-License-Identifier: FSL-1.1-ALv2
# Waits for a fresh simulator's Health setup before the UI tests start (#206).
#
# On a newly created simulator, healthd's main thread stalls early in its launch,
# before it answers any app. Locally that lasts seconds; on a hosted runner it has
# lasted 11 to 20 minutes, and every HealthKit call the app makes in that time waits,
# so tests time out for a reason that has nothing to do with the app. The stall ends
# where healthd loads its health types plugin, then it sets up its database and runs
# its migrations. This waits for that plugin's first log line, then until healthd's
# log quiets down, or gives up after a cap and lets the tests run anyway.
set -euo pipefail

if [[ "$#" -ne 1 ]]; then
  echo "usage: $0 <simulator-udid>" >&2
  exit 2
fi

udid="$1"
window=30        # seconds per quiet check
quiet_lines=70   # healthd lines per window that count as settled
cap=1500         # seconds before giving up

healthd_log() {
  xcrun simctl spawn "$udid" log show --last "${1}s" --style compact \
    --predicate "process == \"healthd\"${2:-}" 2>/dev/null | grep -c 'healthd\[' || true
}

elapsed() { echo $(( SECONDS - started )); }

# The stall is over once healthd has loaded its health types plugin. The first check
# looks back past the launch, since the line can come before this script starts;
# later ones only need the time since the previous check.
health_types_seen() {
  (( $(healthd_log "$1" ' AND category == "health_types"') > 0 ))
}

started=$SECONDS
xcrun simctl launch "$udid" com.apple.Health >/dev/null
lookback=600
until health_types_seen "$lookback" || (( $(elapsed) >= cap )); do
  echo "healthd: still starting ($(elapsed)s)"
  sleep 10
  lookback=30
done
(( $(elapsed) < cap )) && echo "healthd answered after $(elapsed)s"

settled=false
quiet=0
while (( $(elapsed) < cap )); do
  sleep "$window"
  lines="$(healthd_log "$window")"
  echo "healthd: ${lines} log lines in the last ${window}s ($(elapsed)s)"
  if (( lines < quiet_lines )); then
    quiet=$(( quiet + 1 ))
    if (( quiet >= 2 )); then
      settled=true
      break
    fi
  else
    quiet=0
  fi
done
xcrun simctl terminate "$udid" com.apple.Health >/dev/null 2>&1 || true
if $settled; then
  echo "Health settled after $(elapsed)s"
else
  echo "::warning::Health was still busy after ${cap}s; running the UI tests anyway"
fi
