#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
# SPDX-License-Identifier: FSL-1.1-ALv2
#
# Archives the AppStore configuration (#200), exports the IPA, checks it with
# scripts/check-appstore-build.sh, and uploads it to App Store Connect.
#
# usage: scripts/archive-appstore.sh [--no-upload]
#
# Refuses to run on a dirty tree, on an Xcode other than .xcode-version, or on a commit
# that is not on origin/main (VERSIONING.md hotfix rule: build numbers are the commit
# count, so only main keeps them monotonic).
#
# Needs, from $OHE_RELEASE_ENV (default ~/.appstoreconnect/ohe-release.env):
#   ASC_KEY_ID, ASC_ISSUER_ID   App Store Connect API key; the .p8 lives in
#   ASC_KEY_PATH                ~/.appstoreconnect/private_keys/ for altool
#   DEVELOPMENT_TEAM            the team that owns the bundle IDs
# and the App Store provisioning profiles project.yml names, "<bundle id> AppStore",
# installed for the app and the widget.
# Over SSH, unlock the login keychain first or codesign fails (errSecInternalComponent).
set -euo pipefail
cd "$(dirname "$0")/.."

upload=true
[[ "${1:-}" == "--no-upload" ]] && upload=false

die() { echo "archive-appstore: $*" >&2; exit 1; }

[[ -z "$(git status --porcelain)" ]] || die "the working tree is not clean; commit or stash first"

pinned="$(tr -d '[:space:]' < .xcode-version)"
installed="$(xcodebuild -version | sed -n 's/^Xcode //p')"
[[ "$installed" == "$pinned" ]] || die "Xcode $installed is selected; .xcode-version pins $pinned"

git fetch --quiet origin main
git merge-base --is-ancestor HEAD origin/main || die "HEAD is not on origin/main"

env_file="${OHE_RELEASE_ENV:-$HOME/.appstoreconnect/ohe-release.env}"
[[ -f "$env_file" ]] || die "missing $env_file"
# shellcheck source=/dev/null
source "$env_file"
for var in ASC_KEY_ID ASC_ISSUER_ID ASC_KEY_PATH DEVELOPMENT_TEAM; do
  [[ -n "${!var:-}" ]] || die "$var is not set in $env_file"
done
[[ -f "$ASC_KEY_PATH" ]] || die "no API key at $ASC_KEY_PATH"

if ! security show-keychain-info "$HOME/Library/Keychains/login.keychain-db" >/dev/null 2>&1; then
  die "the login keychain is locked; run: security unlock-keychain ~/Library/Keychains/login.keychain-db"
fi

stamp=()
while IFS= read -r setting; do stamp+=("$setting"); done < <(./scripts/version-settings.sh)
build="${stamp[0]#CURRENT_PROJECT_VERSION=}"

out="${OHE_ARCHIVE_DIR:-$HOME/ohe-archives}/build-$build"
[[ ! -e "$out" ]] || die "$out exists; build $build was already archived"
mkdir -p "$out"

./scripts/generate-project.sh >/dev/null

echo "archive-appstore: archiving build $build into $out"
if ! xcodebuild archive \
  -project OpenHealthExporter.xcodeproj \
  -scheme ExporteriOS \
  -configuration AppStore \
  -destination "generic/platform=iOS" \
  -archivePath "$out/KeepMyMetrics.xcarchive" \
  DEVELOPMENT_TEAM="$DEVELOPMENT_TEAM" \
  "${stamp[@]}" >"$out/archive.log" 2>&1; then
  grep -E "error:|errSec" "$out/archive.log" >&2 || true
  die "archive failed; see $out/archive.log"
fi

# Every signed bundle in the archive uses the profile named "<bundle id> AppStore"
# (project.yml, AppStore configuration).
products="$out/KeepMyMetrics.xcarchive/Products/Applications"
profiles=""
for bundle in "$products"/*.app "$products"/*.app/PlugIns/*.appex; do
  id="$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$bundle/Info.plist")"
  profiles+="    <key>$id</key><string>$id AppStore</string>"$'\n'
done
options="$out/ExportOptions.plist"
cat >"$options" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key><string>app-store-connect</string>
  <key>destination</key><string>export</string>
  <key>signingStyle</key><string>manual</string>
  <key>signingCertificate</key><string>Apple Distribution</string>
  <key>teamID</key><string>$DEVELOPMENT_TEAM</string>
  <key>uploadSymbols</key><true/>
  <key>manageAppVersionAndBuildNumber</key><false/>
  <key>provisioningProfiles</key>
  <dict>
$profiles  </dict>
</dict>
</plist>
PLIST
plutil -lint -s "$options"

if ! xcodebuild -exportArchive \
  -archivePath "$out/KeepMyMetrics.xcarchive" \
  -exportOptionsPlist "$options" \
  -exportPath "$out/export" >"$out/export.log" 2>&1; then
  grep -E "error:" "$out/export.log" >&2 || true
  die "export failed; see $out/export.log"
fi
shopt -s nullglob
ipas=("$out"/export/*.ipa)
shopt -u nullglob
[[ ${#ipas[@]} -eq 1 ]] || die "expected one .ipa in $out/export"
ipa="${ipas[0]}"

./scripts/check-appstore-build.sh "$ipa"

if $upload; then
  xcrun altool --upload-app --type ios --file "$ipa" \
    --apiKey "$ASC_KEY_ID" --apiIssuer "$ASC_ISSUER_ID"
  echo "archive-appstore: uploaded build $build; it shows in TestFlight once Apple finishes processing"
else
  echo "archive-appstore: built and checked $ipa (build $build); not uploaded"
fi
