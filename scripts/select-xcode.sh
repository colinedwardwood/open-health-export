#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
# SPDX-License-Identifier: FSL-1.1-ALv2
#
# #206: CI, the soak build and the archive use one exact Xcode, the version and build
# that .xcode-version names. That file is the only place the pin lives.
#
# usage: scripts/select-xcode.sh           find the pinned Xcode under /Applications and
#                                          print its developer dir; on GitHub Actions also
#                                          export DEVELOPER_DIR for the job's later steps
#        scripts/select-xcode.sh --check   fail unless the selected Xcode is the pinned one
#        scripts/select-xcode.sh --pinned  print the pin as "27.2 (27B52)"
set -euo pipefail
cd "$(dirname "$0")/.."

die() { echo "select-xcode: $*" >&2; exit 1; }

read -r version build _ < .xcode-version || true
[[ -n "${version:-}" && -n "${build:-}" ]] || die ".xcode-version must hold '<version> <build>', for example '27.2 27B52'"
pinned="$version ($build)"

# "27.2 (27B52)" for the developer dir $1, from its version.plist: no xcodebuild launch.
describe() {
  local plist="$1/../version.plist"
  [[ -f "$plist" ]] || return 0
  echo "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$plist") ($(/usr/libexec/PlistBuddy -c 'Print :ProductBuildVersion' "$plist"))"
}

case "${1:-}" in
  --pinned) echo "$pinned"; exit 0 ;;
  --check)
    selected="$(describe "${DEVELOPER_DIR:-$(xcode-select -p)}")"
    [[ "$selected" == "$pinned" ]] || die "Xcode ${selected:-<none>} is selected; .xcode-version pins $pinned"
    exit 0 ;;
esac

found=()
for app in /Applications/Xcode*.app; do
  [[ -d "$app" ]] || continue
  dir="$app/Contents/Developer"
  got="$(describe "$dir")"
  found+=("$got at $app")
  [[ "$got" == "$pinned" ]] || continue
  [[ -n "${GITHUB_ENV:-}" ]] && echo "DEVELOPER_DIR=$dir" >> "$GITHUB_ENV"
  echo "$dir"
  exit 0
done
die "no Xcode $pinned under /Applications; found: ${found[*]:-nothing}"
