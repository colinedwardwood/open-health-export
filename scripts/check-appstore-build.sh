#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
# SPDX-License-Identifier: FSL-1.1-ALv2
#
# Checks an AppStore-configuration build (#200), from the final .ipa or a built .app:
#   - the app was compiled with OHE_STORE_BUILD (the paywall is on)
#   - version, build and commit agree (scripts/check-built-versions.sh), commit is clean
#   - the app links StoreKit
#   - Info.plist declares no Health write access and no Bonjour browsing (#301)
#   - each required-reason API the app or widget imports is in that bundle's privacy manifest (#301)
#   - signed builds only: Apple Distribution, no get-task-allow, the App Group on app
#     and widget, and HealthKit with background delivery on the app
#
# usage: scripts/check-appstore-build.sh [--unsigned] <App.ipa|App.app>
# --unsigned skips the signature and entitlement checks, for CI's unsigned build.
set -euo pipefail
cd "$(dirname "$0")/.."

signed=true
[[ "${1:-}" == "--unsigned" ]] && { signed=false; shift; }
target="${1:?usage: scripts/check-appstore-build.sh [--unsigned] <App.ipa|App.app>}"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
if [[ "$target" == *.ipa ]]; then
  ditto -x -k "$target" "$work/ipa"
  shopt -s nullglob
  apps=("$work"/ipa/Payload/*.app)
  shopt -u nullglob
  [[ ${#apps[@]} -eq 1 ]] || { echo "check-appstore-build: expected one app in $target" >&2; exit 1; }
  app="${apps[0]}"
else
  app="$target"
fi

root="$(sed -n 's/^PRODUCT_BUNDLE_IDENTIFIER_ROOT *= *//p' Brand.xcconfig)"
status=0
fail() { echo "check-appstore-build: $*" >&2; status=1; }
read_key() { /usr/libexec/PlistBuddy -c "Print :$2" "$1/Info.plist" 2>/dev/null || true; }
# Prints one key of the entitlements file in $ents (an array prints one item per line).
entitlement() { /usr/libexec/PlistBuddy -c "Print :$1" "$ents" 2>/dev/null || true; }

shopt -s nullglob
widgets=("$app"/PlugIns/*.appex)
shopt -u nullglob
[[ ${#widgets[@]} -eq 1 ]] || fail "expected one widget extension, found ${#widgets[@]}"

./scripts/check-built-versions.sh "$app" || status=1
commit="$(read_key "$app" OHESourceCommit)"
[[ "$commit" != *-dirty ]] || fail "built from a dirty tree ($commit)"
condition="$(read_key "$app" OHEStoreCondition)"
[[ "$condition" == "OHE_STORE_BUILD" ]] || fail "the app was not compiled with OHE_STORE_BUILD ('$condition')"

# #301, HK-06: no Health write access and no Mac companion in 1.0, so neither is declared.
for key in NSHealthUpdateUsageDescription NSBonjourServices; do
  [[ -z "$(read_key "$app" "$key")" ]] || fail "Info.plist declares $key, which 1.0 doesn't use"
done

executable="$app/$(read_key "$app" CFBundleExecutable)"
grep -q '/StoreKit.framework/' <<<"$(otool -L "$executable")" || fail "the app does not link StoreKit"

# #301: every required-reason API each shipped binary (the app and its widget) imports is
# declared in that bundle's own privacy manifest. policycheck (checkRequiredReasonAPIs) is
# the source of truth and scans the sources; this catches the C symbols it can't see, such
# as ones an SDK links in. Keep the two in step.
reasons=(
  '_mach_absolute_time\|systemUptime' NSPrivacyAccessedAPICategorySystemBootTime
  '_statfs\|_statvfs\|_fstatfs\|systemFreeSize\|volumeAvailableCapacity' NSPrivacyAccessedAPICategoryDiskSpace
  '_getattrlist' NSPrivacyAccessedAPICategoryFileTimestamp
  'activeInputModes' NSPrivacyAccessedAPICategoryActiveKeyboards
  'NSUserDefaults' NSPrivacyAccessedAPICategoryUserDefaults
)
# A category counts as declared only with at least one reason, as policycheck treats it.
declares_reason() {
  python3 -I -c '
import plistlib, sys
with open(sys.argv[1], "rb") as f:
    entries = plistlib.load(f).get("NSPrivacyAccessedAPITypes", [])
sys.exit(0 if any(e.get("NSPrivacyAccessedAPIType") == sys.argv[2]
                  and e.get("NSPrivacyAccessedAPITypeReasons") for e in entries) else 1)
' "$1" "$2"
}
for bundle in "$app" "${widgets[@]}"; do
  name="$(basename "$bundle")"
  manifest="$bundle/PrivacyInfo.xcprivacy"
  [[ -f "$manifest" ]] || { fail "$name has no PrivacyInfo.xcprivacy"; continue; }
  binary="$bundle/$(read_key "$bundle" CFBundleExecutable)"
  # A Debug build keeps the code in a .debug.dylib beside a stub; Release has one binary.
  debug_dylib="$binary.debug.dylib"
  symbols="$(nm -u "$binary"; [[ ! -f "$debug_dylib" ]] || nm -u "$debug_dylib")"
  for ((i = 0; i < ${#reasons[@]}; i += 2)); do
    if grep -q -e "${reasons[i]}" <<<"$symbols" && ! declares_reason "$manifest" "${reasons[i+1]}"; then
      fail "$name imports ${reasons[i]} but its PrivacyInfo.xcprivacy doesn't declare ${reasons[i+1]} with a reason"
    fi
  done
done

if $signed; then
  for bundle in "$app" "${widgets[@]}"; do
    name="$(basename "$bundle")"
    ents="$work/$name.entitlements"
    # One codesign call: entitlements on stdout, the signing authority on stderr.
    codesign -dvv --entitlements - --xml "$bundle" >"$ents" 2>"$work/$name.sig" || true
    grep -q '^Authority=Apple Distribution' "$work/$name.sig" || fail "$name is not signed with Apple Distribution"
    [[ "$(entitlement get-task-allow)" != "true" ]] || fail "$name allows get-task-allow"
    grep -qx "[[:space:]]*group.$root" <<<"$(entitlement com.apple.security.application-groups)" \
      || fail "$name lacks the App Group group.$root"
    if [[ "$bundle" == "$app" ]]; then
      [[ "$(entitlement com.apple.developer.healthkit)" == "true" ]] || fail "the app lacks HealthKit"
      [[ "$(entitlement com.apple.developer.healthkit.background-delivery)" == "true" ]] \
        || fail "the app lacks HealthKit background delivery"
    fi
  done
fi

[[ $status -eq 0 ]] && echo "check-appstore-build: $(basename "$target") is a store build$($signed || echo ', unsigned')"
exit $status
