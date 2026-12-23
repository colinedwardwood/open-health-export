#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
# SPDX-License-Identifier: FSL-1.1-ALv2
#
# Publishes landing/ to the Cloudflare Pages project. The publisher's details stay
# out of this public repo: they live in a values file outside git and are filled
# into a temporary copy of the site here, at deploy time. Refuses while any owner
# placeholder ({{...}}) is left in that copy, because a stray one on the privacy
# page is an App Review rejection.
#
# The values file holds KEY=value lines (read, never sourced):
#   PUBLISHER_NAME=...   SUPPORT_EMAIL=...   EFFECTIVE_DATE=...   APP_ID=...(digits)
#   POSTAL_ADDRESS=...   (optional: leave it out to drop the address line)
#
#   CLOUDFLARE_API_TOKEN=... CLOUDFLARE_ACCOUNT_ID=... scripts/deploy-site.sh
#   scripts/deploy-site.sh --render-only DIR   # fill into DIR and stop, to check it
set -euo pipefail
cd "$(dirname "$0")/.."
project="${OHE_PAGES_PROJECT:-keepmymetrics}"
values="${OHE_SITE_VALUES:-$HOME/.config/keepmymetrics/site-values.env}"

[[ -r "$values" ]] || { echo "No values file at $values (set OHE_SITE_VALUES)." >&2; exit 1; }
render_only=false
if [[ "${1:-}" == "--render-only" ]]; then
  render_only=true
  out="${2:?--render-only needs a directory}"
  mkdir -p "$out"
else
  out="$(mktemp -d)"
  trap 'rm -rf "$out"' EXIT
fi
cp -R landing/. "$out/"

# perl reads the values file itself, so no value passes through a shell word.
find "$out" -name '*.html' -print0 | VALUES="$values" xargs -0 perl -0pi -e '
  BEGIN {
    local $/ = "\n";
    open my $f, "<", $ENV{VALUES} or die "cannot read values file\n";
    while (<$f>) {
      next if /^\s*(#|$)/;
      chomp; my ($k, $v) = split /=/, $_, 2;
      die "values file: bad line\n" unless defined $v && $k =~ /^[A-Z_]+$/;
      $v =~ s/&/&amp;/g; $v =~ s/</&lt;/g; $v =~ s/>/&gt;/g; $v =~ s/"/&quot;/g;
      $val{$k} = $v;
    }
    die "values file: APP_ID must be digits\n" if length($val{APP_ID} // "") && $val{APP_ID} !~ /^\d+$/;
    $val{POSTAL_ADDRESS_OR_REMOVE} = $val{POSTAL_ADDRESS};
  }
  s/<br>\s*\{\{POSTAL_ADDRESS_OR_REMOVE\}\}//g unless length($val{POSTAL_ADDRESS} // "");
  s/\{\{([A-Z_]+)\}\}/defined $val{$1} && length $val{$1} ? $val{$1} : "{{$1}}"/ge;
'

if grep -rnE '\{\{[A-Z_]+\}\}' "$out"; then
  echo "Placeholders left after filling from $values (above)." >&2
  exit 1
fi
$render_only && { echo "Filled site in $out"; exit 0; }
: "${CLOUDFLARE_API_TOKEN:?set CLOUDFLARE_API_TOKEN}"
: "${CLOUDFLARE_ACCOUNT_ID:?set CLOUDFLARE_ACCOUNT_ID}"
npx --yes wrangler@3 pages deploy "$out" --project-name "$project" --branch main
