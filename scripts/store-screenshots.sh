#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
# SPDX-License-Identifier: FSL-1.1-ALv2
# Captures the App Store screenshots (#92) on a 6.9" iPhone simulator, from the UI
# tests in Tests/ExporterUITests (testStoreScreenshot*), with synthetic data only.
#
#   scripts/store-screenshots.sh [simulator model] [output folder]
#
# Defaults: "iPhone 17 Pro Max" and build/store-screenshots. The PNGs land in the
# output folder, named 01-run-summary.png and so on; store/en/screenshots.md maps each
# to its caption. macOS only; needs Xcode and xcodegen.
set -euo pipefail

model="${1:-iPhone 17 Pro Max}"
out="${2:-build/store-screenshots}"
name="OHE store screenshots ($model)"

cd "$(dirname "$0")/.."
xcodegen generate >/dev/null

udid="$(xcrun simctl list devices available -j | NAME="$name" python3 -c '
import json, os, sys
for devices in json.load(sys.stdin)["devices"].values():
    for device in devices:
        if device["name"] == os.environ["NAME"]:
            print(device["udid"])
            raise SystemExit
')"
created=false
if [[ -z "$udid" ]]; then
  type_id="$(xcrun simctl list devicetypes -j | MODEL="$model" python3 -c '
import json, os, sys
print(next(t["identifier"] for t in json.load(sys.stdin)["devicetypes"] if t["name"] == os.environ["MODEL"]))
')"
  udid="$(xcrun simctl create "$name" "$type_id")"
  created=true
fi
xcrun simctl boot "$udid" 2>/dev/null || true
xcrun simctl bootstatus "$udid" -b >/dev/null
# Only a new simulator sets up Health on first launch (#206). On one that has run
# before, the wait never sees that setup's log line and sits out its 25-minute cap.
if [[ "$created" == true ]]; then
  bash scripts/warm-simulator-health.sh "$udid"
fi
xcrun simctl status_bar "$udid" override --time 9:41 --dataNetwork wifi --wifiBars 3 \
  --cellularMode active --cellularBars 4 --batteryState charged --batteryLevel 100

# Clear only a folder this script made, never one that holds anything else.
marker=".ohe-store-screenshots"
if [[ -e "$out" && ! -e "$out/$marker" && -n "$(ls -A "$out" 2>/dev/null)" ]]; then
  echo "$out is not empty and wasn't made by this script; choose another folder" >&2
  exit 1
fi
rm -rf "$out"
mkdir -p "$out"
touch "$out/$marker"
tests=()
while IFS= read -r test; do
  tests+=("$test")
done < <(sed -n 's/^[[:space:]]*func \(testStoreScreenshot[A-Za-z0-9_]*\)().*/\1/p' \
  Tests/ExporterUITests/ExporterUITests.swift)

# Built once. The store build has no OTLP destination (D-20), so this one leaves it out.
xcodebuild build-for-testing \
  -project OpenHealthExporter.xcodeproj \
  -scheme ExporteriOS \
  -destination "platform=iOS Simulator,id=$udid" \
  -derivedDataPath "$out/derived" \
  CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= PROVISIONING_PROFILE_SPECIFIER= \
  'OTHER_SWIFT_FLAGS=$(inherited) -D OHE_OBS25_SIZE_BASELINE' >/dev/null
xctestrun="$(ls "$out"/derived/Build/Products/*.xctestrun)"

# Each frame starts from a fresh install, so it shows only its own fixtures: runs
# and history one frame leaves behind would otherwise show up in the next.
bundle_id="$(sed -n 's/^PRODUCT_BUNDLE_IDENTIFIER_ROOT = //p' Brand.xcconfig).ios"
for test in "${tests[@]}"; do
  xcrun simctl uninstall "$udid" "$bundle_id" 2>/dev/null || true
  # xcodebuild hands TEST_RUNNER_ variables to the UI test process without the prefix.
  TEST_RUNNER_OHE_UI_STORE_SCREENSHOTS=1 xcodebuild test-without-building \
    -xctestrun "$xctestrun" \
    -destination "platform=iOS Simulator,id=$udid" \
    -resultBundlePath "$out/$test.xcresult" \
    -only-testing:"ExporteriOSUITests/ExporterUITests/$test"
  xcrun xcresulttool export attachments --path "$out/$test.xcresult" --output-path "$out/attachments/$test"
done
xcrun simctl status_bar "$udid" clear

# The export names files by UUID; each manifest gives the attachment's own name.
python3 - "$out" <<'PY'
import json, pathlib, shutil, sys
out = pathlib.Path(sys.argv[1])
for manifest in sorted((out / "attachments").glob("*/manifest.json")):
    for test in json.loads(manifest.read_text()):
        for item in test["attachments"]:
            name = item["suggestedHumanReadableName"].split("_")[0]
            shutil.copy(manifest.parent / item["exportedFileName"], out / (name + ".png"))
            print(out / (name + ".png"))
PY
