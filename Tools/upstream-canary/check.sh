#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
# SPDX-License-Identifier: FSL-1.1-ALv2
# QA-22: compare declared HA/Mosquitto pins to current upstream stables.
# Never a required PR check. A divergence fails this job and opens one tracking issue.
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
pins_file="${root}/spec/v1.0.0/fixtures/ha-ci/versions.json"
simulate="${SIMULATE_DIVERGENCE:-0}"
# This script's side effect is filing public issues, so it needs a way to be run
# without doing that — locally, and when rehearsing a divergence.
dry_run="${DRY_RUN:-0}"
failed=0
run_url="${GITHUB_SERVER_URL:-https://github.com}/${GITHUB_REPOSITORY:-unknown}/actions/runs/${GITHUB_RUN_ID:-unknown}"
commit="${GITHUB_SHA:-$(git -C "${root}" rev-parse HEAD)}"

normalize() {
  local value="$1"
  value="${value#v}"
  printf '%s' "${value}"
}

latest_non_prerelease() {
  local repo="$1"
  local from_releases
  from_releases="$(
    gh api "repos/${repo}/releases?per_page=30" \
      --jq '[.[] | select(.draft == false and .prerelease == false)][0].tag_name // empty'
  )"
  if [ -n "${from_releases}" ]; then
    printf '%s' "${from_releases}"
    return 0
  fi
  gh api "repos/${repo}/tags?per_page=30" \
    --jq '[.[].name | select(test("(?i)rc|beta|alpha") | not)][0] // empty'
}

open_issue_number() {
  local title="$1"
  gh issue list \
    --state open \
    --limit 100 \
    --search '"QA-22 canary:" in:title' \
    --json number,title \
    --template '{{range .}}{{printf "%v\t%s\n" .number .title}}{{end}}' |
    while IFS=$'\t' read -r number candidate; do
      if [ "${candidate}" = "${title}" ]; then
        printf '%s' "${number}"
        break
      fi
    done
}

# One open issue per canary. A red run rewrites the issue body, so it always names the
# latest run (scripts/upstream-canary-status.py looks for it there), and comments only
# when what the canary observes changes. Unchanged red runs add no comment.
track_issue() {
  local title="$1"
  local observed="$2"
  local body="$3

- Observed version: \`${observed}\`"
  if [ "${dry_run}" = "1" ]; then
    printf 'dry-run would open or update issue: %s\n' "${title}"
    printf '%s\n' "${body}"
    return 0
  fi
  local existing previous
  existing="$(open_issue_number "${title}")"
  if [ -z "${existing}" ]; then
    gh issue create --title "${title}" --body "${body}"
    return 0
  fi
  previous="$(
    gh issue view "${existing}" --json body --jq '.body' |
      sed -n 's/^- Observed version: `\(.*\)`$/\1/p'
  )"
  # Comment before the edit: if the comment fails, the next run still sees the change.
  if [ "${previous}" != "${observed}" ]; then
    gh issue comment "${existing}" --body "Now observing \`${observed}\` (was \`${previous:-unknown}\`). Run: ${run_url}"
  fi
  gh issue edit "${existing}" --body "${body}" >/dev/null
  printf 'updated tracking issue: #%s\n' "${existing}"
}

# A green canary closes its open issue, once.
resolve_issue() {
  local title="$1"
  if [ "${dry_run}" = "1" ]; then
    printf 'dry-run would close issue if open: %s\n' "${title}"
    return 0
  fi
  local existing
  existing="$(open_issue_number "${title}")"
  if [ -n "${existing}" ]; then
    gh issue close "${existing}" --comment "Green again in ${run_url}."
    printf 'closed tracking issue: #%s\n' "${existing}"
  fi
}

if [ -n "${REPORT_SERVICE:-}" ]; then
  contract_title="QA-22 canary: ${REPORT_SERVICE} contract divergence"
  if [ "${REPORT_STATE:-red}" = "green" ]; then
    resolve_issue "${contract_title}"
    exit 0
  fi
  track_issue \
    "${contract_title}" \
    "${REPORT_VERSION:-unknown}" \
    "The nightly contract against ${REPORT_SERVICE} ${REPORT_VERSION:-unknown} failed.

${REPORT_DETAILS:-See the linked workflow run for details.}

- Expected proof: latest-stable startup and contract succeed
- Observed proof: startup or contract failed
- Workflow run: ${run_url}
- Commit: \`${commit}\`

This job is a release gate (QA-22), not a required pull-request check."
  exit 0
fi

current="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["currentStable"])' "${pins_file}")"
oldest="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["oldestInWindow"])' "${pins_file}")"
mosquitto_pin="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["mosquittoTag"])' "${pins_file}")"

ha_latest="$(normalize "$(latest_non_prerelease home-assistant/core)")"
# GitHub Mosquitto tags can exist before Docker Hub publishes a matching
# debian/openssl tag. The contract image is `eclipse-mosquitto:x.y.z`.
mqtt_latest="$(python3 "${root}/Tools/upstream-canary/publishable.py" mosquitto)"

if [ "${simulate}" = "1" ]; then
  current="0.0.0-simulated-pin"
  mosquitto_pin="0.0.0-simulated-pin"
fi

printf 'home-assistant pin=%s oldest=%s latest=%s\n' "${current}" "${oldest}" "${ha_latest}"
printf 'mosquitto pin=%s latest=%s\n' "${mosquitto_pin}" "${mqtt_latest}"

if [ -z "${ha_latest}" ]; then
  printf 'failed to read Home Assistant latest stable\n' >&2
  exit 1
fi
if [ -z "${mqtt_latest}" ]; then
  printf 'failed to read Mosquitto latest stable\n' >&2
  exit 1
fi

ha_title="QA-22 canary: Home Assistant release divergence"
mqtt_title="QA-22 canary: Mosquitto release divergence"

if [ "${ha_latest}" != "${current}" ]; then
  failed=1
  track_issue \
    "${ha_title}" \
    "${ha_latest}" \
    "$(cat <<EOF
The nightly upstream canary found a Home Assistant stable release that does not match the declared pin.

- Expected proof (\`currentStable\`): \`${current}\`
- Observed proof (latest non-prerelease): \`${ha_latest}\`
- Declared \`oldestInWindow\`: \`${oldest}\`
- Workflow run: ${run_url}
- Commit: \`${commit}\`

Bump \`spec/v1.0.0/fixtures/ha-ci/versions.json\` and \`.github/workflows/container-contracts.yml\` after verifying R-89 contracts, or accept this as an open canary until the window is updated.

This job is a release gate (QA-22), not a required pull-request check.
EOF
)"
else
  resolve_issue "${ha_title}"
fi

if [ "${mqtt_latest}" != "${mosquitto_pin}" ]; then
  failed=1
  track_issue \
    "${mqtt_title}" \
    "${mqtt_latest}" \
    "$(cat <<EOF
The nightly upstream canary found a Mosquitto release that does not match the declared pin.

- Expected proof (\`mosquittoTag\`): \`${mosquitto_pin}\`
- Observed proof (latest non-prerelease): \`${mqtt_latest}\`
- Workflow run: ${run_url}
- Commit: \`${commit}\`

Bump the pin in \`spec/v1.0.0/fixtures/ha-ci/versions.json\` and \`.github/workflows/container-contracts.yml\` after verifying R-90 contracts.

This job is a release gate (QA-22), not a required pull-request check.
EOF
)"
else
  resolve_issue "${mqtt_title}"
fi

if [ "${failed}" -ne 0 ]; then
  printf 'upstream canary red\n' >&2
  exit 1
fi

printf 'upstream canary green\n'
