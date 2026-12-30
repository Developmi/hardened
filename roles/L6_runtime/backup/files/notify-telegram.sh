#!/usr/bin/env bash
# notify-telegram.sh - Send backup summary via Telegram Bot API
# Called by restic-backup-all.sh wrapper with per-script status.
# Failure MUST NOT exit non-zero (spec R.6).
#
# Usage: notify-telegram.sh <hostname> <vol-status> <vol-count>
#        notify-telegram.sh <message>     (one argument: sent as it is; this is the form
#                                          backup_alert_command / backup-engine-failed@.service uses)
set -uo pipefail

# shellcheck source=/dev/null
source /etc/restic/env

HOSTNAME="${1:-unknown}"
VOL_STATUS="${2:-?}"
VOL_COUNT="${3:-0}"

# Build summary message
SUMMARY="📦 ${HOSTNAME} Backup Summary
"

# A single argument is a ready-made message (an alert from a failed unit), not a hostname.
if [ "$#" -eq 1 ]; then
    SUMMARY="❌ ${1}"
# Volumes status line
elif [ "$VOL_STATUS" = "OK" ]; then
    SUMMARY="${SUMMARY}✅ volumes: OK (${VOL_COUNT} snapshots)
"
elif [ "$VOL_STATUS" = "STALE" ]; then
    SUMMARY="${SUMMARY}⏰ no successful backup in the last ${VOL_COUNT}h
"
elif [ "$VOL_STATUS" = "SKIPPED" ]; then
    SUMMARY="${SUMMARY}⏭️ volumes: SKIPPED (no config)
"
else
    SUMMARY="${SUMMARY}❌ volumes: FAILED
"
fi

# Send via Telegram Bot API - failure MUST NOT exit non-zero (spec R.6)
# -f turns HTTP errors into a non-zero curl exit; the failure is logged (never the token).
curl -sf --max-time 10 -X POST "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendMessage" \
    -d "chat_id=${TELEGRAM_CHAT_ID}" \
    --data-urlencode "text=${SUMMARY}" \
    -d "parse_mode=HTML" \
    > /dev/null 2>&1 \
    || echo "[notify] WARNING: Telegram delivery failed (curl exit $?)" >&2
