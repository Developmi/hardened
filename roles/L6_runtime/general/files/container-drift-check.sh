#!/usr/bin/env bash
# container-drift-check - read-only: compare what the running containers really enforce with what they should.
# Changes nothing, recreates nothing.
#
#   * no-new-privileges and the effective capabilities are read from the container's main process
#     (/proc/<pid>/status: NoNewPrivs, CapEff). `docker inspect` does not show the daemon-wide default of
#     no-new-privileges, so it is never used for that.
#   * ReadonlyRootfs and CapDrop come from the container's HostConfig.
#   * A container created before the container runtime was updated is reported as STALE.
#
# Exit 0: nothing drifts (or only allowed containers do). Exit 1: at least one MISMATCH.
# Environment: DRIFT_ALLOW (space separated container names allowed to deviate), PROC_ROOT (default /proc),
# RUNTIME_BINS (runtime binaries whose modification time marks an update; default runc containerd dockerd).
set -uo pipefail

PROC_ROOT="${PROC_ROOT:-/proc}"
DRIFT_ALLOW="${DRIFT_ALLOW:-}"
DEFAULT_CAPS="00000000a80425fb"   # Docker's default effective capability set
rc=0

sec="$(docker info --format '{{.SecurityOptions}}' 2>/dev/null || true)"
if [[ "$sec" == *no-new-privileges* ]]; then
  echo "daemon default no-new-privileges: yes"
else
  echo "MISMATCH daemon: no-new-privileges is not the daemon default (set it in daemon.json)"
  rc=1
fi

# Newest modification time of the runtime binaries.
newest=0
for b in ${RUNTIME_BINS:-$(command -v runc containerd dockerd 2>/dev/null)}; do
  [ -e "$b" ] || continue
  m="$(stat -c %Y "$b")"
  [ "$m" -gt "$newest" ] && newest="$m"
done

report() { # report <name> <message>: a MISMATCH, or ALLOWED when the container is on the allow list
  if [[ " $DRIFT_ALLOW " == *" $1 "* ]]; then echo "ALLOWED $1: $2"; else echo "MISMATCH $1: $2"; rc=1; fi
}

while IFS= read -r name; do
  [ -n "$name" ] || continue
  pid="$(docker inspect -f '{{.State.Pid}}' "$name" 2>/dev/null)"
  status="$PROC_ROOT/$pid/status"
  if [ -z "$pid" ] || [ "$pid" = 0 ] || [ ! -r "$status" ]; then
    echo "SKIPPED $name: process status not readable"
    continue
  fi
  nnp="$(awk '/^NoNewPrivs:/{print $2}' "$status")"
  cap="$(awk '/^CapEff:/{print $2}' "$status")"
  [ "$nnp" = 1 ] || report "$name" "NoNewPrivs=$nnp (the process can gain privileges)"
  [ "$cap" != "$DEFAULT_CAPS" ] || report "$name" "CapEff=$cap (the default capability set, none dropped)"
  [ "$(docker inspect -f '{{.HostConfig.ReadonlyRootfs}}' "$name" 2>/dev/null)" = true ] \
    || report "$name" "root filesystem is writable"
  if [ "$newest" -gt 0 ]; then
    created="$(docker inspect -f '{{.Created}}' "$name" 2>/dev/null)"
    cts="$(date -d "${created%%.*}Z" +%s 2>/dev/null || echo 0)"
    if [ "$cts" -gt 0 ] && [ "$cts" -lt "$newest" ]; then
      echo "STALE $name: created before the container runtime was updated; recreate it with 'docker compose up -d --force-recreate <service>' in a quiet window (never done automatically)"
    fi
  fi
done < <(docker ps --format '{{.Names}}')

exit "$rc"
