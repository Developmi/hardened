#!/usr/bin/env bash
# Self-test for the pull/backup exclusion: a backup holds a shared flock, the apps pull takes it exclusively
# and without waiting. A pull that meets a running backup skips the round (exit 0, nothing converged, no failure
# mark), a backup waits a bounded time for a running pull and fails clearly when it times out, backups never block
# each other, and a killed holder never leaves the lock held.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
WORK="$(mktemp -d)"
PIDS=()
# shellcheck disable=SC2329  # runs from the EXIT trap
cleanup() { local p; for p in "${PIDS[@]}"; do kill "$p" 2>/dev/null; done; rm -rf "$WORK"; }
trap cleanup EXIT
fail=0
check() { local d="$1"; shift; if "$@"; then echo "ok: $d"; else echo "FAIL: $d"; fail=1; fi; }
LOCK="$WORK/backup.lock"
mkdir -p "$WORK/venv/venv/bin" "$WORK/state" "$WORK/run"

render() { # render <template> <out> <json vars>
  (cd "$ROOT" && tools/bin/uv run --locked python - "$1" "$2" "$3" <<'PY'
import sys, json, jinja2
env = jinja2.Environment(undefined=jinja2.ChainableUndefined)
t = env.from_string(open(sys.argv[1]).read())
open(sys.argv[2], "w").write(t.render(**json.loads(sys.argv[3])))
PY
  ); chmod +x "$2"
}
PULLVARS="{\"apps_venv_dir\":\"$WORK/venv\",\"apps_state_dir\":\"$WORK/state\",\"apps_runtime_dir\":\"$WORK/run\",\"apps_age_key_file\":\"k\",\"apps_deploy_key_file\":\"k\",\"apps_config_dir\":\"$WORK\",\"apps_repo_url\":\"u\",\"apps_repo_ref\":\"main\",\"apps_repo_playbook\":\"p.yml\",\"apps_verify_signature\":false,\"backup_pull_lock_file\":\"$LOCK\"}"
render "$ROOT/roles/L5_apps/templates/hardened-apps-pull.sh.j2" "$WORK/pull.sh" "$PULLVARS"
sed -i "s#/run/hardened-apps.lock#$WORK/apps.lock#" "$WORK/pull.sh"
for wait in 1 20; do
  render "$ROOT/roles/L6_runtime/backup/templates/backup-engine.sh.j2" "$WORK/engine-$wait.sh" "{\"_app_name\":\"app\",\"_p\":{\"backup\":{}},\"backup_engine_quiesce_lib\":\"/nonexistent\",\"restic_appdata_repo_url\":\"r\",\"backup_pull_lock_file\":\"$LOCK\",\"backup_lock_wait_seconds\":$wait}"
done
render "$ROOT/roles/L6_runtime/backup/templates/backup-tier1.sh.j2" "$WORK/tier1.sh" "{\"restic_appdata_repo_url\":\"r\",\"backup_pull_lock_file\":\"$LOCK\",\"backup_lock_wait_seconds\":1}"

# Stand-in ansible-pull: records the run and can hold for a while.
cat >"$WORK/venv/venv/bin/ansible-pull" <<STUB
#!/bin/sh
echo run >>"$WORK/pull.log"
sleep "\${PULL_HOLD:-0}"
STUB
chmod +x "$WORK/venv/venv/bin/ansible-pull"
# shellcheck disable=SC2329  # called through command substitution
pull() { PULL_HOLD="${1:-0}" "$WORK/pull.sh" 2>&1; }
# A backup that got the lock fails at the next step (no /etc/restic/env in the sandbox): that proves it passed the lock.
# shellcheck disable=SC2329  # passed to check by name
passed() { grep -q 'restic/env not readable' <<<"$1"; }
# shellcheck disable=SC2329  # called by name
hold_shared() { flock -s "$LOCK" sleep "$1" & PIDS+=($!); sleep 0.3; }

# 1. A pull alone converges.
out="$(pull)"; rc=$?
check "pull alone runs" bash -c "[ $rc -eq 0 ] && [ \"\$(wc -l <'$WORK/pull.log')\" = 1 ] && [ -f '$WORK/state/last-success' ]"
rm -f "$WORK/pull.log" "$WORK/state/last-success"

# 2. A pull meeting a running backup skips the round without failing.
hold_shared 3
out="$(pull)"; rc=$?
check "pull skips while a backup runs (exit 0)" test $rc -eq 0
check "pull says why" grep -qi 'backup' <<<"$out"
check "skipped pull converges nothing" bash -c "[ ! -e '$WORK/pull.log' ] && [ ! -e '$WORK/state/last-success' ]"
wait
# 3. Backups never block each other: a second backup passes while the first holds the shared lock.
hold_shared 4
start=$SECONDS; out="$("$WORK/engine-1.sh" 2>&1)"; el=$((SECONDS - start))
check "a second backup does not wait for the first" bash -c "[ $el -lt 1 ]"
check "second backup got the lock" passed "$out"
out="$("$WORK/tier1.sh" 2>&1)"; check "tier1 shares the lock" passed "$out"
wait
# 4. A backup waits for a running pull, within its limit.
(PULL_HOLD=3 "$WORK/pull.sh" >/dev/null 2>&1 &) ; sleep 0.7
start=$SECONDS; out="$("$WORK/engine-20.sh" 2>&1)"; el=$((SECONDS - start))
check "backup waited for the pull" bash -c "[ $el -ge 1 ]"
check "backup ran after the pull" passed "$out"
wait; sleep 0.3
(PULL_HOLD=4 "$WORK/pull.sh" >/dev/null 2>&1 &) ; sleep 0.7
out="$("$WORK/engine-1.sh" 2>&1)"; rc=$?
check "backup times out with a clear error" bash -c "[ $rc -ne 0 ]"
check "timeout message names the pull" grep -qi 'pull' <<<"$out"
check "a timed-out backup did not run" bash -c "! grep -q 'restic/env' <<<'$out'"
sleep 4
# 5. A killed holder never leaves the lock held.
flock -s "$LOCK" sleep 100 & hp=$!; sleep 0.3; kill -9 $hp; wait $hp 2>/dev/null
out="$(pull)"; rc=$?
check "pull runs after a holder was killed" bash -c "[ $rc -eq 0 ] && [ -e '$WORK/pull.log' ]"
exit $fail
