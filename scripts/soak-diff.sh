#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
# SPDX-License-Identifier: FSL-1.1-ALv2
#
# #210: whether a change since the soak's release candidate restarts the R-88 soak
# (qa/soak/PROTOCOL.md). Mechanical, so the call isn't made case by case.
#
# usage: scripts/soak-diff.sh <rc-tag> [<ref>, default HEAD]
#
# Exit status and verdict:
#    0  no soak impact: nothing that ships in the iPhone app changed
#   10  mini-soak: only copy or assets changed; run the 72-hour mini-soak and the UI suite
#   20  restart: the shipped binary's behaviour may have changed; start a new 21-day soak
#    2  usage error
set -euo pipefail
cd "$(dirname "$0")/.."

[[ $# -ge 1 && $# -le 2 ]] || { echo "usage: scripts/soak-diff.sh <rc-tag> [<ref>]" >&2; exit 2; }
base="$1"
head="${2:-HEAD}"
for ref in "$base" "$head"; do
  git rev-parse --verify --quiet "$ref^{commit}" >/dev/null || { echo "soak-diff: no such ref: $ref" >&2; exit 2; }
done

restart=()
copy=()
# --no-renames lists both sides of a move, so moving a file out of a shipped path counts.
# -z gives raw paths: a quoted non-ASCII path would match no pattern.
while IFS= read -r -d '' path; do
  case "$path" in
    Sources/TestSupport/*)
      ;; # test doubles; not linked into the app
    *.xcstrings | *.xcassets/* | Apps/Icon/* | NOTICE)
      copy+=("$path") ;;
    # What the app and widget targets in project.yml build from, the packages they link,
    # the pinned Xcode, and the scripts that select the toolchain, stamp, generate the
    # project and archive the store build. Tests/AutomationTests checks every project.yml
    # source of those targets, and every script archive-appstore.sh runs before the
    # archive is exported, lands here.
    Sources/* | Apps/Exporter-iOS/* | Apps/StatusWidget/* | Apps/AppShared/* \
      | project.yml | Package.swift | Package.resolved | .xcode-version | *.xcconfig \
      | scripts/select-xcode.sh | scripts/version-settings.sh | scripts/generate-project.sh \
      | scripts/archive-appstore.sh)
      restart+=("$path") ;;
  esac
done < <(git diff -z --name-only --no-renames "$base" "$head")

if ((${#restart[@]})); then
  echo "soak-diff: $base..$head: RESTART the 21-day soak; the shipped binary changed:"
  printf '  %s\n' "${restart[@]}"
  exit 20
fi
if ((${#copy[@]})); then
  echo "soak-diff: $base..$head: MINI-SOAK: copy or assets only; run the 72-hour mini-soak and the UI suite:"
  printf '  %s\n' "${copy[@]}"
  exit 10
fi
echo "soak-diff: $base..$head: no soak impact; nothing that ships in the iPhone app changed"
