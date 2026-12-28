#!/usr/bin/env bash
# Self-test for the unified backup engine: a database dump that fails must never leave a snapshot
# behind, and a good dump must. Renders the real template and runs it against stubbed docker/restic;
# the restic stub behaves like restic: `--stdin-from-command` stores nothing when the command fails.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TEMPLATE="$ROOT/roles/L6_runtime/backup/templates/backup-engine.sh.j2"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/bin"

PG_PROFILE='{"method": "pg_dump", "db_type": "postgres", "db_container": "testdb", "db_user": "appuser", "db_name": "appdb", "db_auth": "socket"}'
render() {
    "$ROOT/tools/bin/uv" run --locked --project "$ROOT" python - "$TEMPLATE" "$1" <<'PY'
import sys, json, jinja2
tpl = jinja2.Template(open(sys.argv[1]).read(), keep_trailing_newline=True)
print(tpl.render(
    _app_name="testapp",
    _p={"backup": json.loads(sys.argv[2])},
    restic_appdata_repo_url="local:repo",
    backup_engine_quiesce_lib="/nonexistent",
    backup_tar_image="stub",
))
PY
}
# engine <name> <profile json>: render the real template into $WORK/<name>.sh
engine() { render "$2" | sed "s#/etc/restic/env#$WORK/env#g" >"$WORK/$1.sh"; }
engine engine "$PG_PROFILE"
: >"$WORK/env"

cat >"$WORK/bin/docker" <<'S'
#!/usr/bin/env bash
case "$1" in
    inspect) [ -n "${STUB_VALKEY_CMD:-}" ] && printf '%s\n' "$STUB_VALKEY_CMD"; exit 0 ;;
    ps) [ -n "${STUB_TIER1:-}" ] && printf 'testdb postgres:17-alpine\ncache valkey/valkey:8-alpine\n'; exit 0 ;;
    exec)
        case "$*" in
            *python3*) while [ "$1" != python3 ]; do shift; done; shift; exec python3 "$@" ;;
            *printenv*) echo "${STUB_PG_USER:-appuser}"; exit 0 ;;
            *pg_dumpall*) [[ "$*" == *"-U appuser"* ]] || { echo 'pg_dumpall: role does not exist' >&2; exit 1; }
                          echo "CREATE TABLE t (id int);"; exit 0 ;;
            *"CONFIG GET"*) printf '%b' "${STUB_VALKEY_CONFIG:-}"; exit 0 ;;
            *dump.rdb*) [ -n "${STUB_NO_RDB:-}" ] && { echo "cat: can't open '/data/dump.rdb'" >&2; exit 1; }; echo RDBDATA; exit 0 ;;
            *valkey-cli*) exit 0 ;;
            *pg_dump*) if [ -n "${STUB_EXPECT_PWD:-}" ] && [[ "$*" != *"-e PGPASSWORD"* ]]; then echo "credential not forwarded" >&2; exit 1; fi
                       if [ -n "${STUB_DUMP_FAIL:-}" ]; then echo "pg_dump: role does not exist" >&2; exit 1; fi
                       echo "CREATE TABLE t (id int);" ;;
        esac ;;
esac
S
cat >"$WORK/bin/restic" <<'S'
#!/usr/bin/env bash
# Stored data lands in $STUB_REPO/snapshot only when the data source succeeds, like restic.
if [ "$1" = forget ]; then echo "$*" >>"$STUB_REPO/forget"; exit 0; fi
[ "$1" = backup ] || exit 0
echo "$*" >"$STUB_REPO/backup-args"; echo "$*" >>"$STUB_REPO/backup-log"
shift
mode=stdin
for a in "$@"; do [ "$a" = --stdin-from-command ] && mode=cmd; done
if [ "$mode" = cmd ]; then
    while [ "$#" -gt 0 ] && [ "$1" != -- ]; do shift; done
    shift
    "$@" >"$STUB_REPO/data" || exit 1
else
    cat >"$STUB_REPO/data"
fi
cp "$STUB_REPO/data" "$STUB_REPO/snapshot"
S
chmod +x "$WORK/bin/docker" "$WORK/bin/restic"

fail=0
# run <name> <expect: ok|fail> [VAR=value ...]
run() {
    local name=$1 want=$2 rc
    shift 2
    rm -rf "$WORK/repo"; mkdir -p "$WORK/repo"
    env PATH="$WORK/bin:$PATH" STUB_REPO="$WORK/repo" "$@" bash "$WORK/${ENGINE:-engine}.sh" >"$WORK/out" 2>&1
    rc=$?
    if [ "$want" = ok ] && { [ "$rc" -ne 0 ] || [ ! -s "$WORK/repo/snapshot" ]; }; then
        echo "FAIL - $name (exit $rc, snapshot $([ -e "$WORK/repo/snapshot" ] && echo saved || echo missing))"; sed 's/^/       /' "$WORK/out"; fail=1
    elif [ "$want" = fail ] && { [ "$rc" -eq 0 ] || [ -e "$WORK/repo/snapshot" ]; }; then
        echo "FAIL - $name (exit $rc, snapshot $([ -e "$WORK/repo/snapshot" ] && echo saved || echo missing))"; sed 's/^/       /' "$WORK/out"; fail=1
    else
        echo "ok   - $name"
    fi
}

run "a good dump is stored" ok
gunzip -c "$WORK/repo/snapshot" 2>/dev/null | grep -q 'CREATE TABLE' || { echo "FAIL - the stored dump is not the gzip of the SQL"; fail=1; }
run "a failing dump fails the run and stores no snapshot" fail STUB_DUMP_FAIL=1
run "the password variable still reaches the dump through the restic child" ok PGPASSWORD=secret STUB_EXPECT_PWD=1

# SQLite: a consistent copy of a live WAL database, pruned to the retention window after each run.
SQLITE_PROFILE='{"method": "sqlite", "db_type": "sqlite", "db_container": "testdb", "db_path": "/data/records.db", "retention_within": "30d"}'
mkdir -p "$WORK/data"
sed_db() { sed "s#/data/records.db#$WORK/data/records.db#g" "$WORK/$1.sh" >"$WORK/$1-local.sh"; }
engine sqlite "$SQLITE_PROFILE"; sed_db sqlite
python3 -I - "$WORK/data/records.db" <<'PY'
import sqlite3, sys
c = sqlite3.connect(sys.argv[1]); c.execute("pragma journal_mode=wal")
c.execute("create table consents (email text)"); c.execute("insert into consents values ('a@example.test')"); c.commit()
w = sqlite3.connect(sys.argv[1]); w.execute("insert into consents values ('b@example.test')"); w.commit()
PY
ENGINE=sqlite-local run "a live SQLite database is stored" ok
gunzip -c "$WORK/repo/snapshot" >"$WORK/restored.db" 2>/dev/null
[ "$(python3 -I -c "import sqlite3,sys;c=sqlite3.connect(sys.argv[1]);print(c.execute('pragma integrity_check').fetchone()[0], c.execute('select count(*) from consents').fetchone()[0])" "$WORK/restored.db")" = "ok 2" ] \
    || { echo "FAIL - the restored SQLite copy is not intact with both rows"; fail=1; }
grep -q -- '--tag db,sqlite,testapp' "$WORK/repo/backup-args" || { echo "FAIL - snapshot is not tagged db,sqlite,<app>"; fail=1; }
for want in '--keep-within 30d' '--group-by host,tags' '--prune'; do
    grep -q -- "$want" "$WORK/repo/forget" || { echo "FAIL - retention did not run forget with $want"; fail=1; }
done
rm -f "$WORK/data/records.db"
ENGINE=sqlite-local run "a missing SQLite database fails the run and stores no snapshot" fail
[ ! -e "$WORK/repo/forget" ] || { echo "FAIL - a failed backup must not prune older snapshots"; fail=1; }
printf 'not a database' >"$WORK/data/records.db"
ENGINE=sqlite-local run "a corrupt SQLite database fails the run and stores no snapshot" fail
engine bad '{"method": "sqlite", "db_type": "sqlite", "db_container": "testdb", "db_path": "/data/x db;rm", "retention_within": "30d"}'
ENGINE=bad run "an unsafe database path is refused" fail
engine badret '{"method": "sqlite", "db_type": "sqlite", "db_container": "testdb", "db_path": "/data/records.db", "retention_within": "forever; rm"}'
ENGINE=badret run "an invalid retention is refused before any backup" fail

# Tier1: databases found by image are dumped with the account the container was created with, a failing
# dump stores no snapshot and fails the run, and it never hides the other databases.
T1="${TIER1_TEMPLATE:-$ROOT/roles/L6_runtime/backup/templates/backup-tier1.sh.j2}"
"$ROOT/tools/bin/uv" run --locked --project "$ROOT" python - "$T1" <<'PY' | sed "s#/etc/restic/env#$WORK/env#g" >"$WORK/tier1.sh"
import sys, jinja2
print(jinja2.Template(open(sys.argv[1]).read(), keep_trailing_newline=True).render(restic_appdata_repo_url="local:repo"))
PY
ENGINE=tier1 run "tier1 stores the database and the cache" ok STUB_TIER1=1
if ! { grep -q 'tier1,postgresql,testdb' "$WORK/repo/backup-log" && grep -q 'tier1,valkey,cache' "$WORK/repo/backup-log"; }; then
    echo "FAIL - tier1 did not store both databases"; fail=1
fi
rm -rf "$WORK/repo"; mkdir -p "$WORK/repo"
env PATH="$WORK/bin:$PATH" STUB_REPO="$WORK/repo" STUB_TIER1=1 STUB_PG_USER=other bash "$WORK/tier1.sh" >"$WORK/out" 2>&1
rc=$?
[ "$rc" -ne 0 ] || { echo "FAIL - tier1 reported success after a failed dump"; fail=1; }
grep -q 'RDBDATA' "$WORK/repo/snapshot" || { echo "FAIL - a failing database hid the other one"; fail=1; }
! grep -q 'CREATE TABLE' "$WORK/repo/snapshot" || { echo "FAIL - a failed dump was kept as a snapshot"; fail=1; }
[ "$fail" -ne 0 ] || echo "ok   - a failing dump stores nothing, fails the run and never hides the other database"

# A Valkey is skipped (with a log line) only when its configuration shows persistence is off: `save` empty
# and `appendonly no`, from the server itself or, when it demands a password, from its own command line.
# Anything else that fails to dump stays a failure.
t1() { # t1 <label> <expected rc: ok|fail> <skip: yes|no> [env...]
    local label="$1" want="$2" skip="$3"; shift 3
    rm -rf "$WORK/repo"; mkdir -p "$WORK/repo"
    env PATH="$WORK/bin:$PATH" STUB_REPO="$WORK/repo" STUB_TIER1=1 "$@" bash "$WORK/tier1.sh" >"$WORK/out" 2>&1
    rc=$?
    if [ "$want" = ok ] && [ "$rc" -ne 0 ]; then echo "FAIL - $label: the run failed"; sed 's/^/    /' "$WORK/out"; fail=1; return; fi
    if [ "$want" = fail ] && [ "$rc" -eq 0 ]; then echo "FAIL - $label: the run reported success"; fail=1; return; fi
    if [ "$skip" = yes ]; then
        grep -q 'SKIP.*cache.*persistence is off' "$WORK/out" || { echo "FAIL - $label: no skip line in the log"; fail=1; return; }
        ! grep -q 'tier1,valkey' "$WORK/repo/backup-log" || { echo "FAIL - $label: a skipped Valkey stored a snapshot"; fail=1; return; }
    else
        ! grep -q 'SKIP' "$WORK/out" || { echo "FAIL - $label: skipped though persistence is not known to be off"; fail=1; return; }
    fi
    echo "ok   - $label"
}
OFF_CFG='save\n\nappendonly\nno\n'
NOAUTH='NOAUTH Authentication required.\n'
t1 "a Valkey with persistence off (asked to the server) is skipped" ok yes STUB_VALKEY_CONFIG="$OFF_CFG"
t1 "a Valkey with persistence off (from its command line, password required) is skipped" ok yes \
    STUB_VALKEY_CONFIG="$NOAUTH" STUB_NO_RDB=1 STUB_VALKEY_CMD='["valkey-server","/run/secrets/CONF","--save","","--appendonly","no"]'
t1 "a Valkey that persists and needs a password still fails when it cannot be dumped" fail no \
    STUB_VALKEY_CONFIG="$NOAUTH" STUB_NO_RDB=1 STUB_VALKEY_CMD='["valkey-server","/run/secrets/CONF"]'
t1 "a Valkey with only appendonly off is not skipped" fail no \
    STUB_VALKEY_CONFIG="$NOAUTH" STUB_NO_RDB=1 STUB_VALKEY_CMD='["valkey-server","--appendonly","no"]'
t1 "a Valkey that persists is dumped" ok no STUB_VALKEY_CONFIG='save\n3600 1\nappendonly\nno\n'

[ "$fail" -eq 0 ] && echo ok
exit "$fail"
