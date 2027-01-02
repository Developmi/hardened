#!/usr/bin/env bash
# Fails when the edge can no longer pull bans: CrowdSec or the relay is down, the key is refused, or the
# edge container cannot reach the API through the host firewall.
# Usage: caddy-crowdsec-check.sh <local API URL> <file holding the X-Api-Key header> [edge container]
set -euo pipefail
url="$1" header="$2" edge="${3:-}"
if ! curl -fsS --max-time 10 -H "@$header" -o /dev/null "$url/v1/decisions?ip=127.0.0.1"; then
  echo "The edge cannot reach the CrowdSec local API at $url: the ban list is no longer updated." >&2
  exit 1
fi
[ -n "$edge" ] && docker inspect "$edge" >/dev/null 2>&1 || exit 0
# shellcheck disable=SC2016 # expanded inside the container
if ! docker exec "$edge" sh -c 'wget -q -T 10 -O /dev/null "$CROWDSEC_LAPI_URL/health"'; then
  echo "The container $edge cannot reach the CrowdSec local API: the ban list is no longer updated." >&2
  exit 1
fi
