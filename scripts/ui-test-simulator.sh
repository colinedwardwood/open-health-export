#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
# SPDX-License-Identifier: FSL-1.1-ALv2
# Prints the UDID of the simulator the XCUITest suite runs on, for one device family.
#
# Picking whichever device the runner happens to list first makes the accessibility
# audits unreproducible: contrast findings depend on where content lands relative to
# the navigation and tab bars, so two iPhones of different sizes disagree about the
# same commit. The model is therefore named here, and an image that no longer carries
# it fails loudly instead of silently auditing a different screen.
set -euo pipefail

if [[ "$#" -ne 1 ]]; then
  echo "usage: $0 <iPhone|iPad>" >&2
  exit 2
fi

family="$1"
# The UI suite and its audits are written against iOS 26. iOS 27 changes Apple's
# Health permission sheet and adds audit checks; moving the suite is tracked
# separately, so until then the newest iOS 26 runtime is used even when Xcode is 27.
runtime="${OHE_UI_TEST_RUNTIME:-com.apple.CoreSimulator.SimRuntime.iOS-26}"

case "$family" in
  iPhone) models=("iPhone 17 Pro" "iPhone 17" "iPhone 16 Pro") ;;
  iPad) models=("iPad Pro 11-inch (M5)" "iPad Pro 11-inch (M4)" "iPad Air 11-inch (M3)") ;;
  *)
    echo "unknown device family: $family" >&2
    exit 2
    ;;
esac

devices="$(xcrun simctl list devices available -j)"

for model in "${models[@]}"; do
  udid="$(
    MODEL="$model" RUNTIME="$runtime" python3 -c '
import json, os, sys
model = os.environ["MODEL"]
devices = json.load(sys.stdin)["devices"]
# Newest matching runtime first, so a pinned model resolves the same way on an image
# that carries several runtimes.
for runtime in sorted(devices, reverse=True):
    if not runtime.startswith(os.environ["RUNTIME"]):
        continue
    for device in devices[runtime]:
        if device["name"] == model:
            print(device["udid"])
            sys.exit(0)
' <<<"$devices"
  )"
  if [[ -n "$udid" ]]; then
    echo "Using pinned $family simulator: $model ($udid)" >&2
    echo "$udid"
    exit 0
  fi
done

echo "None of the pinned $family simulators are installed on $runtime: ${models[*]}" >&2
echo "Installed $family devices:" >&2
FAMILY="$family" python3 -c '
import json, os, sys
family = os.environ["FAMILY"]
devices = json.load(sys.stdin)["devices"]
for runtime in sorted(devices, reverse=True):
    for device in devices[runtime]:
        if family in device["name"]:
            print("  " + device["name"] + " (" + runtime + ")")
' <<<"$devices" >&2
exit 1
