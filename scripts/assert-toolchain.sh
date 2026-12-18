#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
# SPDX-License-Identifier: FSL-1.1-ALv2
#
# The Xcode pin (#206). .xcode-version holds the version on line 1 and the exact build
# on line 2; CI, the soak build and the archive all use that one Xcode.
#
#   assert-toolchain.sh           fail unless the selected Xcode is the pinned build
#   assert-toolchain.sh --select  first xcode-select the installed Xcode with that build
set -euo pipefail
cd "$(dirname "$0")/.."

version="$(sed -n 1p .xcode-version)"
build="$(sed -n 2p .xcode-version)"
if [[ -z "$version" || -z "$build" ]]; then
  echo "assert-toolchain: .xcode-version needs the version and the build on two lines" >&2
  exit 2
fi

if [[ "${1:-}" == "--select" ]]; then
  # Found by build, not by name: runner images, release Macs and developer machines
  # name their Xcode bundles differently.
  for app in /Applications/Xcode*.app; do
    found="$(/usr/libexec/PlistBuddy -c 'Print :ProductBuildVersion' "$app/Contents/version.plist" 2>/dev/null || true)"
    if [[ "$found" == "$build" ]]; then
      sudo xcode-select -s "$app"
      break
    fi
  done
fi

selected="$(xcodebuild -version)"
actual_version="$(sed -n 's/^Xcode //p' <<<"$selected")"
actual_build="$(sed -n 's/^Build version //p' <<<"$selected")"
if [[ "$actual_version" != "$version" || "$actual_build" != "$build" ]]; then
  echo "assert-toolchain: Xcode $actual_version ($actual_build) is selected;" \
    ".xcode-version pins Xcode $version ($build). Install it and run $0 --select." >&2
  exit 1
fi
echo "Xcode $version ($build), as pinned"
