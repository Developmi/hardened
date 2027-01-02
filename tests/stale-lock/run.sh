#!/usr/bin/env bash
# Runs the pinned restic against a scratch repository: a lock left by a killed run is reported, a lock held
# by a running one is not, and the report never removes a lock.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
IMAGE="$(awk -F'"' '/^restic_image:/ {print $2}' "$ROOT/roles/L6_runtime/backup/defaults/main.yml")"
SCRIPT="$ROOT/roles/L6_runtime/backup/files/restic-stale-lock-check.sh"
WORK="$(mktemp -d)"
CID=
PID=
# shellcheck disable=SC2329 # run by the EXIT trap
cleanup() { [ -n "$PID" ] && kill "$PID" 2>/dev/null; [ -n "$CID" ] && docker rm -f "$CID" >/dev/null 2>&1; rm -rf "$WORK"; }
trap cleanup EXIT
fail=0
check() { local d="$1"; shift; if "$@"; then echo "ok: $d"; else echo "FAIL: $d"; fail=1; fi; }

CID="$(timeout 200 docker create "$IMAGE")"
docker cp "$CID:/usr/bin/restic" "$WORK/restic" >/dev/null || { echo "FAIL: cannot get restic"; exit 1; }
export PATH="$WORK:$PATH" RESTIC_PASSWORD=test RESTIC_CACHE_DIR="$WORK/cache" RESTIC_ENV_FILE="$WORK/env"
export STACK_PATHS_CONF="$WORK/no-stack"
: >"$WORK/env"
restic -r "$WORK/repo" init >/dev/null || { echo "FAIL: init"; exit 1; }
locks() { restic -r "$WORK/repo" --no-lock list locks | wc -l; }

# A backup that waits for its input holds a lock for as long as it runs.
mkfifo "$WORK/in"
restic -r "$WORK/repo" backup --stdin <"$WORK/in" >/dev/null 2>&1 &
PID=$!
exec 9>"$WORK/in"
for _ in $(seq 60); do [ "$(locks)" -ge 1 ] && break; sleep 0.5; done
check "the running backup holds a lock" test "$(locks)" -ge 1
check "a lock of a running backup is not reported" bash "$SCRIPT" "$WORK/repo"

kill -9 "$PID"; wait "$PID" 2>/dev/null; PID=; exec 9>&-
out="$(RESTIC_STALE_LOCK_MINUTES=0 bash "$SCRIPT" "$WORK/repo" 2>&1)"; rc=$?
check "a lock left by a killed backup fails the check" test "$rc" -ne 0
check "the report says how to remove it" grep -q 'restic .*unlock' <<<"$out"
check "the check never removes a lock" test "$(locks)" -ge 1
check "a repository that cannot be read fails the check" bash -c "! bash '$SCRIPT' '$WORK/nothing' >/dev/null 2>&1"
# A lock nobody can read may be stale: silence would hide it for ever.
rm -f "$WORK"/repo/locks/*
printf 'not a lock' >"$WORK/repo/locks/$(openssl rand -hex 32)"
bash "$SCRIPT" "$WORK/repo" >/dev/null 2>&1; rc=$?
check "an unreadable lock fails the check" test "$rc" -ne 0

[ "$fail" -eq 0 ] && echo "stale-lock: ok"
exit "$fail"
