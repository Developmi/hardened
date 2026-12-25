#!/usr/bin/env bash
# restic-backup-all.sh - L6 Runtime Backup Wrapper
# Runs volumes-only backup (app data dumps handled by L5 backup role per ADR-09).
# Collects exit code, fires Telegram notification, then exits non-zero when any
# backup failed so systemd records the failure (Telegram is not the only signal).
set -uo pipefail

set -a
# shellcheck source=/dev/null
source /etc/restic/env
set +a

LOG_FILE="/var/log/restic/backup.log"

# Ensure log directory exists
mkdir -p "$(dirname "$LOG_FILE")"

{
    echo "=== Backup started $(date -Iseconds) ==="

    declare -A RESULTS
    declare -A SNAPSHOT_COUNTS

    # --- Docker Volumes (runtime state only) ---
    echo "--- Docker Volumes ---"
    if timeout 15m /usr/local/bin/restic-backup-volumes.sh; then
        RESULTS[volumes]="OK"
        mkdir -p /var/lib/restic && touch /var/lib/restic/last-success
        SNAPSHOT_COUNTS[volumes]=$(restic snapshots --tag volumes --compact 2>/dev/null | grep -c '^[a-f0-9]\{8\}' || echo "0")
    else
        [ "$?" -eq 124 ] && echo "Volumes backup TIMED OUT after 15m"
        RESULTS[volumes]="FAILED"
        SNAPSHOT_COUNTS[volumes]="0"
    fi

    # --- Notification (always fires before the exit code is decided) ---
    /usr/local/bin/notify-telegram.sh "$(hostname)" \
        "${RESULTS[volumes]:-SKIPPED}" "${SNAPSHOT_COUNTS[volumes]:-0}" \
        || true

    echo "=== Backup finished $(date -Iseconds) ==="
} >> "$LOG_FILE" 2>&1

# Surface failures to systemd; the notification above has already fired.
[ "${RESULTS[volumes]:-SKIPPED}" = "FAILED" ] && exit 1
exit 0
