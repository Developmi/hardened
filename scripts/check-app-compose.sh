#!/usr/bin/env bash
# check-app-compose.sh - Enforce app compose rules: ports bound to 127.0.0.1,
# images pinned by digest, and memory limits declared.
set -uo pipefail

rc=0
for f in "$@"; do
    awk -v file="$f" '
        /^[[:space:]]*#/ { next }
        /^[[:space:]]+image:/ && $0 !~ /@sha256:/ { printf "%s:%d: image not pinned by digest: %s\n", file, NR, $0; bad=1 }
        /^[[:space:]]+- "?([0-9.]+:)?[0-9]+:[0-9]+/ && $0 !~ /- "?127\.0\.0\.1:/ { printf "%s:%d: port not bound to 127.0.0.1: %s\n", file, NR, $0; bad=1 }
        /^[[:space:]]+(memory:|mem_limit:)/ { limits=1 }
        /^[[:space:]]+image:/ { images=1 }
        END {
            if (images && !limits) { printf "%s: no memory limit declared\n", file; bad=1 }
            exit bad
        }' "$f" >&2 || rc=1
done
exit "$rc"
