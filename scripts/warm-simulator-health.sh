#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
# SPDX-License-Identifier: FSL-1.1-ALv2
# Runs a fresh simulator's first Health setup before the UI tests start (#206).
#
# On a newly created simulator, healthd sets up its database and runs its migrations
# the first time any app touches Health. On a hosted runner that takes minutes, and
# every HealthKit call the app makes waits for it, so the first test to touch Health
# times out for a reason that has nothing to do with the app. Opening the Health app
# starts that work; this waits until healthd's log quiets down, or gives up after
# a cap and lets the tests run anyway.
set -euo pipefail

if [[ "$#" -ne 1 ]]; then
  echo "usage: $0 <simulator-udid>" >&2
  exit 2
fi

udid="$1"
window=30        # seconds of log counted per check
quiet_lines=70   # healthd lines per window that count as settled
cap=900          # seconds before giving up

healthd_lines() {
  xcrun simctl spawn "$udid" log show --last "${window}s" --style compact \
    --predicate 'process == "healthd"' 2>/dev/null | grep -c 'healthd\[' || true
}

started=$SECONDS
xcrun simctl launch "$udid" com.apple.Health >/dev/null
quiet=0
while (( SECONDS - started < cap )); do
  sleep "$window"
  lines="$(healthd_lines)"
  echo "healthd: ${lines} log lines in the last ${window}s ($(( SECONDS - started ))s)"
  if (( lines < quiet_lines )); then
    quiet=$(( quiet + 1 ))
    (( quiet >= 2 )) && break
  else
    quiet=0
  fi
done
xcrun simctl terminate "$udid" com.apple.Health >/dev/null 2>&1 || true
if (( quiet >= 2 )); then
  echo "Health settled after $(( SECONDS - started ))s"
else
  echo "::warning::Health was still busy after ${cap}s; running the UI tests anyway"
fi
