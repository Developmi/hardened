#!/usr/bin/env bash
# check-origin-pull-ca.sh - The CA behind `tls_client_auth: cloudflare` must be Cloudflare's Authenticated
# Origin Pulls CA (the one that signs the client certificate Cloudflare presents to the origin), not the
# Origin CA (which signs origin server certificates), a placeholder, or an expired file.
# Source: https://developers.cloudflare.com/ssl/static/authenticated_origin_pull_ca.pem
# Usage: check-origin-pull-ca.sh <ca.pem> [sha256-fingerprint]   (the fingerprint argument is for self-tests)
# ORIGIN_PULL_CA_MIN_DAYS (default 30): refuse a file that expires sooner.
set -uo pipefail

PINNED_SHA256="9A:1A:C2:B4:BE:15:F9:F2:7E:EE:20:A7:34:CB:A4:E9:89:8F:61:00:1B:3B:D7:C8:4B:69:B5:6A:3E:25:A2:B9"
file=${1:-}; want=${2:-$PINNED_SHA256}; days=${ORIGIN_PULL_CA_MIN_DAYS:-30}

die() { echo "$file: $*" >&2; exit 1; }
[ -f "$file" ] || die "not found. Fetch the official CA from https://developers.cloudflare.com/ssl/static/authenticated_origin_pull_ca.pem"
grep -q 'REPLACE_ME' "$file" && die "still the placeholder. Replace it with Cloudflare's Authenticated Origin Pulls CA"
openssl x509 -in "$file" -noout 2>/dev/null || die "not a PEM certificate"
have=$(openssl x509 -in "$file" -noout -fingerprint -sha256 | sed 's/.*=//')
[ "$have" = "$want" ] || die "is not Cloudflare's Authenticated Origin Pulls CA (sha256 $have, expected $want). The Origin CA roots (origin_ca_*_root.pem) are a different CA"
openssl x509 -in "$file" -noout -checkend $(( days * 86400 )) >/dev/null || die "expires within $days days or is already expired. Fetch the current CA and update PINNED_SHA256 in this script"
exit 0
