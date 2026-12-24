#!/usr/bin/env bash
# restic-backup-stale-check.sh - Fail when no backup has succeeded recently.
# Independent of Telegram delivery: the failing systemd unit is the signal,
# the notification is best effort. Stamp is written by restic-backup-all.sh.
set -uo pipefail

STAMP="/var/lib/restic/last-success"
MAX_AGE_HOURS="${RESTIC_MAX_AGE_HOURS:-26}"

if [ -f "$STAMP" ] && [ -n "$(find "$STAMP" -mmin "-$((MAX_AGE_HOURS * 60))")" ]; then
    exit 0
fi

echo "[stale-check] No successful backup in the last ${MAX_AGE_HOURS}h (stamp: $STAMP)" >&2
/usr/local/bin/notify-telegram.sh "$(hostname)" "STALE" "$MAX_AGE_HOURS" || true
exit 1
