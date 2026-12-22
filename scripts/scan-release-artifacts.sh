#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
# SPDX-License-Identifier: FSL-1.1-ALv2
set -euo pipefail

if [[ "$#" -ne 2 ]]; then
  echo "usage: $0 <ios-products-directory> <macos-products-directory>" >&2
  exit 2
fi

ios_products="$1"
macos_products="$2"
canary_source="Sources/Redaction/Canary.swift"

for path in "$ios_products" "$macos_products" "$canary_source"; do
  if [[ ! -e "$path" ]]; then
    echo "Release artifact scan input does not exist: $path" >&2
    exit 1
  fi
done

shopt -s nullglob
ios_apps=("$ios_products"/*.app)
if [[ "${#ios_apps[@]}" -ne 1 ]]; then
  echo "Expected exactly one iOS app in $ios_products; found ${#ios_apps[@]}" >&2
  exit 1
fi

widget_extensions=("${ios_apps[0]}"/PlugIns/*.appex)
if [[ "${#widget_extensions[@]}" -ne 1 ]]; then
  echo "Expected exactly one widget extension in ${ios_apps[0]}/PlugIns; found ${#widget_extensions[@]}" >&2
  exit 1
fi

macos_apps=("$macos_products"/*.app)
if [[ "${#macos_apps[@]}" -ne 1 ]]; then
  echo "Expected exactly one macOS app in $macos_products; found ${#macos_apps[@]}" >&2
  exit 1
fi

scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT

# Read the names in RedactionCanary.tokens and resolve their values from the declarations
# in the same Swift source. The release gate therefore follows corpus changes automatically
# instead of maintaining a second hand-copied canary list.
python3 - "$canary_source" > "$scratch/canaries" <<'PY'
import re
import sys
from pathlib import Path

source = Path(sys.argv[1]).read_text()
marker = "public static let tokens: [String] = ["
if source.count(marker) != 1:
    raise SystemExit("Expected exactly one RedactionCanary.tokens declaration")

declarations, remainder = source.split(marker, 1)
token_body = remainder.split("]", 1)[0]
values = dict(re.findall(r'public static let (\w+) = "([^"]+)"', declarations))
names = re.findall(r"^\s*(\w+),\s*$", token_body, re.MULTILINE)
if not names:
    raise SystemExit("RedactionCanary.tokens contains no canaries")

for name in names:
    if name not in values:
        raise SystemExit(f"Canary {name!r} is not a direct string declaration")
    print(values[name])
PY

cat > "$scratch/fault-seams" <<'EOF'
ExportFaultLocation
ExportFaultInjector
NoExportFaults
afterRead
afterTransform
afterEnqueueBeforeDestinationWrite
afterDestinationWriteBeforeAck
afterAckBeforeRelease
duringAnchorPersist
OHE_PROCESS_EXIT_SEAM
EOF

# #69 / #74: UI-test and debug hooks. Every override is DEBUG-only and listed in
# qa/test-overrides.md. The names below are the ones known today; the OHE_* pattern
# in the loop below catches a hook nobody added to this list.
cat > "$scratch/test-hooks" <<'EOF'
ForUITests
UITestFixtures
TestUserPresenceAuthenticator
OHE_ACCESSIBILITY_MATRIX
OHE_FAIL_DATA_SAVE
OHE_FORCE_METERED_PATH
OHE_SEED_ANCHOR_HOLD
OHE_SEED_BACKGROUND_REFRESH
OHE_HEALTHKIT_UNAVAILABLE
OHE_IPAD_ONLY_EXPORTER
OHE_OPEN_URL
OHE_RESET_FIRST_RUN
OHE_RESET_SEEDED_SURFACES
OHE_SEED_DESTINATION_STATUS
OHE_SEED_ICLOUD_FOLDER
OHE_SEED_LIMITED_HISTORY
OHE_SEED_LOCAL_EXPORT_FOLDER
OHE_SEED_NOTIFICATION_AUTHORIZATION
OHE_TEST_USER_PRESENCE
OHE_UI_SKIP_NOTIFICATIONS
OHE_UI_SYNTHETIC_SAMPLES
OHE_UNLOCK_STATE
EOF

# #56 / UX-3: the engineering harness, its debug copy and its test controls must not
# ship. These are the strings it showed, read from the whole iOS app bundle rather than
# the executable alone, because string catalogs compile into resource files.
cat > "$scratch/harness-strings" <<'EOF'
M0 harness
Time to first screen
R-73 is a background-launch budget
Run R-70
Demo export never reads HealthKit
Type local-file to confirm demo export
posts one R-40 notice
Send traceparent header
Send traceparent to Mac companion
OTLP collector URL
Enable OTLP collector
Preview OTLP payload
HarnessView
HarnessExport
EOF

bundle_executable() {
  local bundle="$1"
  local platform="$2"
  local plist executable binary

  if [[ "$platform" == "macos" ]]; then
    plist="$bundle/Contents/Info.plist"
    executable="$(
      /usr/libexec/PlistBuddy -c "Print :CFBundleExecutable" "$plist"
    )"
    binary="$bundle/Contents/MacOS/$executable"
  else
    plist="$bundle/Info.plist"
    executable="$(
      /usr/libexec/PlistBuddy -c "Print :CFBundleExecutable" "$plist"
    )"
    binary="$bundle/$executable"
  fi

  if [[ ! -f "$binary" ]]; then
    echo "Bundle executable does not exist: $binary" >&2
    exit 1
  fi

  # QA-20's release-only assertion: private-data debug logging may not be enabled
  # in any shipped bundle. Enabling DEBUG is independently caught by the seam scan.
  if /usr/libexec/PlistBuddy -c "Print :OSLogPreferences:Enable-Private-Data" "$plist" >/dev/null 2>&1; then
    echo "Release bundle enables private-data debug logging: $plist" >&2
    exit 1
  fi

  printf '%s\n' "$binary"
}

binaries=(
  "$(bundle_executable "${ios_apps[0]}" ios)"
  "$(bundle_executable "${widget_extensions[0]}" ios)"
  "$(bundle_executable "${macos_apps[0]}" macos)"
)

if [[ "${#binaries[@]}" -eq 0 ]]; then
  echo "Release artifact scan found zero binaries" >&2
  exit 1
fi

# D-20 (#202): the OTLP destination sends nothing in 1.0, so its Add entry is Debug only.
printf '%s\n' add-otlp > "$scratch/release-hidden"

cat "$scratch/fault-seams" "$scratch/canaries" "$scratch/test-hooks" "$scratch/release-hidden" > "$scratch/forbidden"
found=0
for binary in "${binaries[@]}"; do
  echo "Scanning release binary: $binary"
  if otool -L "$binary" | grep -Ei 'grpc|swift[_-]?nio|NIOPosix|SwiftProtobuf|OpenTelemetry'; then
    echo "OBS-25: release binary links a forbidden telemetry transport dependency: $binary" >&2
    found=1
  fi
  if nm -u "$binary" | grep -Ei 'grpc|swift[_-]?nio|NIOPosix|SwiftProtobuf|OpenTelemetry'; then
    echo "OBS-25: release binary imports a forbidden telemetry transport symbol: $binary" >&2
    found=1
  fi
  # D-08b (#68): the iPhone app sells the one-time unlock, so it may link StoreKit.
  # The widget and the Mac companion sell nothing and still may not.
  if [[ "$binary" != "${binaries[0]}" ]]; then
    if otool -L "$binary" | grep -F "StoreKit.framework"; then
      echo "R-110: release binary links StoreKit: $binary" >&2
      found=1
    fi
    if nm -u "$binary" | grep -E 'StoreKit|SK(Product|Payment|Receipt|Transaction)'; then
      echo "R-110: release binary imports StoreKit symbols: $binary" >&2
      found=1
    fi
  fi
  strings "$binary" > "$scratch/strings"
  # A gate that reads nothing passes everything. Any real Mach-O carries far more
  # than this, so an empty or truncated read is a broken scan, not a clean binary.
  extracted="$(wc -l < "$scratch/strings")"
  if [[ "$extracted" -lt 100 ]]; then
    echo "Release artifact scan read only $extracted strings from $binary" >&2
    exit 1
  fi
  while IFS= read -r forbidden; do
    if grep -F -- "$forbidden" "$scratch/strings"; then
      echo "Forbidden release string leaked into $binary: $forbidden" >&2
      found=1
    fi
  done < "$scratch/forbidden"
  # No environment-variable-style name belongs in a shipped binary at all.
  if grep -E -- 'OHE_[A-Z][A-Z0-9_]+' "$scratch/strings"; then
    echo "#69: OHE_* hook name leaked into $binary" >&2
    found=1
  fi
done

while IFS= read -r harness_string; do
  if grep -rFa -- "$harness_string" "${ios_apps[0]}" >/dev/null 2>&1; then
    echo "UX-3: harness string shipped in ${ios_apps[0]}: $harness_string" >&2
    found=1
  fi
done < "$scratch/harness-strings"

if [[ "$found" -ne 0 ]]; then
  exit 1
fi

echo "Release artifact scan passed: scanned ${#binaries[@]} binaries"
