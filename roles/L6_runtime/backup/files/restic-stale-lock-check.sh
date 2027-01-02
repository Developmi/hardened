#!/usr/bin/env bash
# restic-stale-lock-check.sh <repository>... - Fail when a repository carries a stale lock.
# A running restic renews its lock every 5 minutes, so one older than 30 minutes was left by a run that died.
# It only reports: `restic unlock` is the operator's call. The stack repository is added where it is used.
set -uo pipefail

set -a
# shellcheck source=/dev/null
source "${RESTIC_ENV_FILE:-/etc/restic/env}"
set +a

max="${RESTIC_STALE_LOCK_MINUTES:-30}"
repos=("$@")
[ -f "${STACK_PATHS_CONF:-/etc/restic/backup-paths.conf}" ] && repos+=("$RESTIC_REPOSITORY")
rc=0

for repo in "${repos[@]}"; do
    if ! ids="$(restic -r "$repo" --no-lock list locks)"; then
        echo "[stale-lock] cannot list the locks of $repo" >&2
        rc=1
        continue
    fi
    for id in $ids; do
        age="$(restic -r "$repo" --no-lock cat lock "$id" 2>/dev/null | python3 -I -c '
import json, re, sys
from datetime import datetime, timezone
stamp = re.sub(r"\.\d+", "", json.load(sys.stdin)["time"]).replace("Z", "+00:00")
print(int((datetime.now(timezone.utc) - datetime.fromisoformat(stamp)).total_seconds() // 60))
' 2>/dev/null)" || {
            # A lock that is gone belonged to a run that just ended; one that stays and cannot be read
            # may be stale for ever.
            if grep -qx "$id" <<<"$(restic -r "$repo" --no-lock list locks 2>/dev/null)"; then
                echo "[stale-lock] cannot read lock $id of $repo" >&2
                rc=1
            fi
            continue
        }
        if [ "$age" -ge "$max" ]; then
            echo "[stale-lock] lock $id in $repo is $age minutes old; check that no backup is running, then: restic -r $repo unlock" >&2
            rc=1
        fi
    done
done
exit "$rc"
