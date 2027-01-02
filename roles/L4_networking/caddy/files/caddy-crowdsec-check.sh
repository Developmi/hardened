#!/usr/bin/env bash
# Fails when the edge can no longer pull bans: CrowdSec or the relay is down, or the key is refused.
# Usage: caddy-crowdsec-check.sh <local API URL> <file holding the X-Api-Key header>
set -euo pipefail
url="$1" header="$2"
if ! curl -fsS --max-time 10 -H "@$header" -o /dev/null "$url/v1/decisions?ip=127.0.0.1"; then
  echo "The edge cannot reach the CrowdSec local API at $url: the ban list is no longer updated." >&2
  exit 1
fi
