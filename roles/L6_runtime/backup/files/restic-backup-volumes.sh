#!/usr/bin/env bash
# restic-backup-volumes.sh - Backup paths from /etc/restic/backup-paths.conf
# Reads paths from config file, tars each and pipes to restic --stdin.
# A run that backed up nothing, or whose tar failed, exits non-zero: a green
# unit must mean data reached the repository.
set -uo pipefail

set -a
# shellcheck source=/dev/null
source "${RESTIC_ENV_FILE:-/etc/restic/env}"
set +a

# Ensure cache dir exists (belt-and-suspenders: env exports it, but mkdir guarantees)
mkdir -p "${RESTIC_CACHE_DIR:-/var/cache/restic}"

TAG="volumes"
PATHS_CONF="${RESTIC_PATHS_CONF:-/etc/restic/backup-paths.conf}"

if [ ! -f "$PATHS_CONF" ]; then
    echo "[$TAG] ERROR: no backup paths config found at $PATHS_CONF - nothing was backed up."
    exit 1
fi

BACKUP_COUNT=0
FAIL_COUNT=0

while IFS= read -r BACKUP_PATH; do
    # Skip empty lines and comments
    [[ -z "$BACKUP_PATH" || "$BACKUP_PATH" =~ ^[[:space:]]*# ]] && continue

    # Trim whitespace
    BACKUP_PATH=$(echo "$BACKUP_PATH" | xargs)

    if [ ! -e "$BACKUP_PATH" ]; then
        echo "[$TAG] WARNING: Path not found - $BACKUP_PATH - skipping."
        continue
    fi

    # Create a safe filename from the path
    SAFE_NAME=$(echo "$BACKUP_PATH" | sed 's|^/||; s|/|_|g')
    PARENT=$(dirname "$BACKUP_PATH")
    BASENAME=$(basename "$BACKUP_PATH")

    echo "[$TAG] Backing up: $BACKUP_PATH → ${SAFE_NAME}.tar.gz"

    # Tar piped directly to restic - zero disk footprint
    # tar exit 1 ("file changed while reading") is tolerated; 2 or more means
    # the archive is not trustworthy, so it fails the path even when restic
    # accepted the stream.
    tar czf - \
        --exclude='*.key' --exclude='.env' --exclude='*.pem' \
        --exclude='*credentials*' --exclude='*secret*' --exclude='hardened-apps' \
        --ignore-failed-read --warning=no-file-changed \
        -C "$PARENT" "$BASENAME" 2>/dev/null | \
        restic backup --stdin --stdin-filename "${SAFE_NAME}.tar.gz" \
            --tag "$TAG"
    PIPE_EXITS=("${PIPESTATUS[@]}")
    TAR_EXIT=${PIPE_EXITS[0]}
    RESTIC_EXIT=${PIPE_EXITS[1]}
    if [ "$TAR_EXIT" -ge 2 ]; then
        FAIL_COUNT=$((FAIL_COUNT + 1))
        echo "[$TAG] FAILED: $BACKUP_PATH (tar exit $TAR_EXIT)"
    elif [ "$RESTIC_EXIT" -eq 0 ]; then
        BACKUP_COUNT=$((BACKUP_COUNT + 1))
        echo "[$TAG] OK: $BACKUP_PATH"
    else
        FAIL_COUNT=$((FAIL_COUNT + 1))
        echo "[$TAG] FAILED: $BACKUP_PATH (restic exit $RESTIC_EXIT)"
    fi
done < "$PATHS_CONF"

echo "[$TAG] Volumes backup complete: ${BACKUP_COUNT} succeeded, ${FAIL_COUNT} failed."

# Post-backup forget (inline, no --prune per design D.5)
restic forget --tag "$TAG" --keep-daily 7 --keep-weekly 4 --keep-monthly 3 \
    || echo "[$TAG] WARNING: forget failed; old snapshots were not trimmed."

if [ "$FAIL_COUNT" -gt 0 ]; then
    exit 1
fi
if [ "$BACKUP_COUNT" -eq 0 ]; then
    echo "[$TAG] ERROR: no usable path in $PATHS_CONF - nothing was backed up."
    exit 1
fi
