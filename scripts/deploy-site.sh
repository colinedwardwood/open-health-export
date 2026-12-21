#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
# SPDX-License-Identifier: FSL-1.1-ALv2
#
# Publishes landing/ to the Cloudflare Pages project. Refuses while any owner
# placeholder ({{...}} or APP_ID) is left, because a stray one on the privacy
# page is an App Review rejection.
#
#   CLOUDFLARE_API_TOKEN=... CLOUDFLARE_ACCOUNT_ID=... scripts/deploy-site.sh
set -euo pipefail
cd "$(dirname "$0")/.."
site=landing
project="${OHE_PAGES_PROJECT:-keepmymetrics}"

if grep -rnE '\{\{[A-Z_]+\}\}|idAPP_ID' "$site"; then
  echo "Placeholders left in $site/ (above). Fill them before deploying." >&2
  exit 1
fi
: "${CLOUDFLARE_API_TOKEN:?set CLOUDFLARE_API_TOKEN}"
: "${CLOUDFLARE_ACCOUNT_ID:?set CLOUDFLARE_ACCOUNT_ID}"
npx --yes wrangler@3 pages deploy "$site" --project-name "$project" --branch main
