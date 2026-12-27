#!/usr/bin/env bash
# Self-test for the on-demand restore check (`make verify-restore`): renders the real template and
# runs it against stubbed docker/restic. The latest snapshot must be restored into a private scratch
# directory, proven readable (SQLite integrity check, PostgreSQL loaded into a disposable container
# without a network), reported as counts only, and the scratch copy must always be deleted.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TEMPLATE="$ROOT/roles/L6_runtime/backup/templates/verify-restore.sh.j2"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/bin" "$WORK/state"

render() { # name profile-json
    "$ROOT/tools/bin/uv" run --locked --project "$ROOT" python - "$TEMPLATE" "$2" <<'PY' |
import sys, json, jinja2
tpl = jinja2.Template(open(sys.argv[1]).read(), keep_trailing_newline=True)
print(tpl.render(_app_name="testapp", _p={"backup": json.loads(sys.argv[2])},
                 restic_appdata_repo_url="local:repo",
                 backup_restore_verify_root="/var/lib/backup-restore-verify"))
PY
        sed "s#/etc/restic/env#$WORK/env#g; s#/var/lib/backup-restore-verify#$WORK/scratch-root#g" >"$WORK/$1.sh"
}
render sqlite '{"method": "sqlite", "db_type": "sqlite", "db_container": "livedb", "db_path": "/data/records.db"}'
render pg '{"method": "pg_dump", "db_type": "postgres", "db_container": "livedb", "db_user": "appuser", "db_name": "appdb"}'
: >"$WORK/env"

cat >"$WORK/bin/docker" <<'S'
#!/usr/bin/env bash
echo "$*" >>"$STUB_STATE/docker"
case "$1" in
    inspect) [ -z "${STUB_ABSENT:-}" ] && { [[ "$*" == *Config.Image* ]] && echo "postgres:test"; exit 0; } || exit 1 ;;
    run) echo stubcontainer ;;
    logs) printf 'ready to accept connections\nready to accept connections\n' ;;
    exec)
        [[ "$*" == *livedb* ]] && { echo "LIVE DATA TOUCHED" >>"$STUB_STATE/violation"; exit 1; }
        if [[ "$*" == *"-d appdb"* && "$*" == *"-c"* ]]; then echo "3|42"
        elif [[ "$*" == *"-d appdb"* ]]; then cat >/dev/null; [ -z "${STUB_PSQL_FAIL:-}" ] || exit 1
        fi ;;
esac
exit 0
S
cat >"$WORK/bin/restic" <<'S'
#!/usr/bin/env bash
echo "$*" >>"$STUB_STATE/restic"
[ "$1" = restore ] || exit 0
[ -z "${STUB_RESTORE_FAIL:-}" ] || exit 1
target=""; while [ "$#" -gt 0 ]; do [ "$1" = --target ] && target=$2; shift; done
cp "$STUB_SNAPSHOT" "$target/testapp_dump.gz"
S
chmod +x "$WORK/bin/docker" "$WORK/bin/restic"

# A real SQLite database (two rows, one table) and its gzip, like the engine stores it.
python3 -I - "$WORK/good.db" <<'PY'
import sqlite3, sys
c = sqlite3.connect(sys.argv[1]); c.execute("create table consents (email text)")
c.executemany("insert into consents values (?)", [("a@example.test",), ("b@example.test",)]); c.commit()
PY
gzip -c "$WORK/good.db" >"$WORK/good.gz"
printf 'not a database' | gzip -c >"$WORK/bad.gz"
printf 'CREATE TABLE t (id int);' | gzip -c >"$WORK/dump.sql.gz"

fail=0
# run <name> <script> <snapshot> <expect ok|fail> [VAR=value ...]
run() {
    local name=$1 script=$2 snap=$3 want=$4 rc
    shift 4
    rm -rf "$WORK/state" "$WORK/scratch-root"; mkdir -p "$WORK/state"
    env PATH="$WORK/bin:$PATH" STUB_STATE="$WORK/state" STUB_SNAPSHOT="$snap" "$@" bash "$WORK/$script.sh" >"$WORK/out" 2>&1
    rc=$?
    local left; left=$(find "$WORK/scratch-root" -mindepth 1 2>/dev/null | wc -l)
    if { [ "$want" = ok ] && [ "$rc" -ne 0 ]; } || { [ "$want" = fail ] && [ "$rc" -eq 0 ]; }; then
        echo "FAIL - $name (exit $rc)"; sed 's/^/       /' "$WORK/out"; fail=1
    elif [ "$left" -ne 0 ]; then echo "FAIL - $name left the restored copy behind"; fail=1
    elif [ -e "$WORK/state/violation" ]; then echo "FAIL - $name touched the live database"; fail=1
    elif grep -q 'example.test' "$WORK/out"; then echo "FAIL - $name printed data, not counts"; fail=1
    else echo "ok   - $name"; fi
}

run "a good SQLite snapshot restores and passes the integrity check" sqlite "$WORK/good.gz" ok
grep -q 'integrity=ok tables=1 rows=2' "$WORK/out" || { echo "FAIL - the counts are missing from the report"; fail=1; }
for want in '--host' '--tag testapp'; do
    grep -q -- "$want" "$WORK/state/restic" || { echo "FAIL - restore must pick the latest snapshot of this app and host ($want)"; fail=1; }
done
run "a corrupt SQLite snapshot fails the check" sqlite "$WORK/bad.gz" fail
run "a failing restore fails the check" sqlite "$WORK/good.gz" fail STUB_RESTORE_FAIL=1
run "an app that is not on this host is skipped" sqlite "$WORK/good.gz" ok STUB_ABSENT=1
grep -q restore "$WORK/state/restic" 2>/dev/null && { echo "FAIL - an absent app must not restore anything"; fail=1; }

run "a PostgreSQL dump loads into a disposable container" pg "$WORK/dump.sql.gz" ok
grep -q 'tables=3 rows=42' "$WORK/out" || { echo "FAIL - the PostgreSQL counts are missing from the report"; fail=1; }
grep -q -- '--network none' "$WORK/state/docker" || { echo "FAIL - the disposable container must have no network"; fail=1; }
grep -E -q -- '(^| )(-p|-P|--publish)( |$)' "$WORK/state/docker" && { echo "FAIL - the disposable container must not publish ports"; fail=1; }
grep -q '^rm -f' "$WORK/state/docker" || { echo "FAIL - the disposable container was not removed"; fail=1; }
run "a PostgreSQL dump that does not load fails the check and removes the container" pg "$WORK/dump.sql.gz" fail STUB_PSQL_FAIL=1
grep -q '^rm -f' "$WORK/state/docker" || { echo "FAIL - the disposable container was not removed after a failure"; fail=1; }

[ "$fail" -eq 0 ] && echo ok
exit "$fail"
