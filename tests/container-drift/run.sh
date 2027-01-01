#!/usr/bin/env bash
# Self-test for the container drift check: it measures what really runs (NoNewPrivs and CapEff from the process
# status, never from docker inspect), compares it with the expectation, reports stale containers after a runtime
# update, and never changes anything (stand-in docker, fake /proc).
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
fail=0
check() { local d="$1"; shift; if "$@"; then echo "ok: $d"; else echo "FAIL: $d"; fail=1; fi; }
SCRIPT="$ROOT/roles/L6_runtime/general/files/container-drift-check.sh"
mkdir -p "$WORK/bin" "$WORK/proc/101" "$WORK/proc/102"
DEFCAP=00000000a80425fb
proc() { printf 'Name:\tx\nNoNewPrivs:\t%s\nCapEff:\t%s\n' "$2" "$3" >"$WORK/proc/$1/status"; }
proc 101 1 0000000000000000    # tight: everything dropped
proc 102 0 $DEFCAP             # loose: default caps, privileges can grow
touch -d '2 days ago' "$WORK/runc"
cat >"$WORK/bin/docker" <<STUB
#!/bin/sh
echo "\$*" >>"$WORK/docker.log"
case "\$1" in
  info) echo "[name=seccomp,profile=builtin name=no-new-privileges]" ;;
  ps) printf 'tight\nloose\n' ;;
  inspect)
    name="\$4"; fmt="\$3"
    case "\$fmt" in
      *State.Pid*) [ "\$name" = tight ] && echo 101 || echo 102 ;;
      *ReadonlyRootfs*) [ "\$name" = tight ] && echo true || echo false ;;
      *CapDrop*) [ "\$name" = tight ] && echo "[ALL]" || echo "[]" ;;
      *Created*) [ "\$name" = tight ] && date -u -d '3 days ago' +%Y-%m-%dT%H:%M:%S.000000000Z || date -u -d '1 day ago' +%Y-%m-%dT%H:%M:%S.000000000Z ;;
    esac ;;
esac
STUB
chmod +x "$WORK/bin/docker"
run() { env PATH="$WORK/bin:/usr/bin:/bin" PROC_ROOT="$WORK/proc" RUNTIME_BINS="$WORK/runc" "$@" bash "$SCRIPT" 2>&1; }

out="$(run)"; rc=$?
check "a loose container makes the check fail" test $rc -ne 0
check "the tight container is clean" bash -c "! grep -q '^MISMATCH tight' <<<\"\$1\"" _ "$out"
check "no-new-privileges is measured from the process" grep -q 'MISMATCH loose: NoNewPrivs=0' <<<"$out"
check "capabilities are measured from the process" grep -q 'MISMATCH loose: CapEff=00000000a80425fb' <<<"$out"
check "a writable root filesystem is reported" grep -q 'MISMATCH loose: root filesystem is writable' <<<"$out"
check "a container older than the runtime is reported" grep -q 'STALE tight' <<<"$out"
check "a newer container is not stale" bash -c "! grep -q 'STALE loose' <<<\"\$1\"" _ "$out"
check "the daemon default is reported" grep -q 'daemon default no-new-privileges: yes' <<<"$out"
check "stale advice never recreates anything" grep -q 'up -d --force-recreate' <<<"$out"
check "no-new-privileges is never read from docker inspect" bash -c "! grep -q 'NoNewPrivileges\|HostConfig.SecurityOpt' '$WORK/docker.log'"
check "only read-only docker verbs are used" bash -c "! grep -Eq '^(run|rm|stop|kill|exec|restart|create|start) ' '$WORK/docker.log'"
out="$(run DRIFT_ALLOW='loose')"; rc=$?
check "an allowed container does not fail the check" test $rc -eq 0
check "an allowed container is still listed" grep -q 'ALLOWED loose' <<<"$out"
exit $fail
