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
import os, sys, json, jinja2
tpl = jinja2.Template(open(sys.argv[1]).read(), keep_trailing_newline=True)
print(tpl.render(
    _app_name="testapp",
    _p={"backup": json.loads(sys.argv[2])},
    restic_appdata_repo_url="local:repo",
    backup_engine_quiesce_lib=os.environ.get("QUIESCE_LIB", "/nonexistent"),
    backup_tar_image="stub",
))
PY
}
# engine <name> <profile json>: render the real template into $WORK/<name>.sh
engine() { render "$2" | sed "s#/etc/restic/env#$WORK/env#g; s#/run/hardened-backup.lock#$WORK/backup.lock#g" >"$WORK/$1.sh"; }
engine engine "$PG_PROFILE"
: >"$WORK/env"

cat >"$WORK/bin/docker" <<'S'
#!/usr/bin/env bash
case "$1" in
    inspect)
        if [[ "$*" == *".Mounts"* ]]; then
            # Like docker: a --format template with an unclosed {{range}} is an error, and without
            # {{"\n"}} the entries are glued together on one line.
            fmt="${*: -1}"
            [ "$(grep -o '{{range' <<<"$fmt" | wc -l)" -eq "$(grep -o '{{end}}' <<<"$fmt" | wc -l)" ] \
                || { echo "template parsing error: unexpected EOF" >&2; exit 1; }
            sep=''; [[ "$fmt" == *'{{"\n"}}'* ]] && sep=$'\n'
            while IFS= read -r m; do [ -n "$m" ] && printf '%s%s' "$m" "$sep"; done <<<"${STUB_MOUNTS:-}"
            exit 0
        fi
        [ -n "${STUB_VALKEY_CMD:-}" ] && printf '%s\n' "$STUB_VALKEY_CMD"; exit 0 ;;
    ps) [ -n "${STUB_TIER1:-}" ] && printf 'testdb postgres:17-alpine\ncache valkey/valkey:8-alpine\n'
        [ -n "${STUB_PGVECTOR:-}" ] && printf 'vecdb pgvector/pgvector:pg17\n'
        [ -n "${STUB_MONGO:-}" ] && printf 'docs mongo:7\n'
        exit 0 ;;
    pause|unpause) echo "$1" >>"$STUB_REPO/pause-log"; [ "$1" = pause ] && [ -n "${STUB_PAUSE_FAIL:-}" ] && exit 1; [ "$1" = pause ] && [ -n "${STUB_PAUSE_KILL:-}" ] && { kill -TERM "$PPID"; exit 143; }; exit 0 ;;
    run)
        # The tar container: root cannot read a file only its owner may read unless DAC_READ_SEARCH is added.
        [ -n "${STUB_TAR_FAIL:-}" ] && { echo "tar: boom" >&2; exit 1; }
        if [ -n "${STUB_RESTRICTED:-}" ] && [[ "$*" == *"--cap-drop ALL"* ]] && [[ "$*" != *"--cap-add DAC_READ_SEARCH"* ]]; then
            echo "tar: can't open './config': Permission denied" >&2; exit 1
        fi
        for a in "$@"; do case "$a" in *:/data:ro) echo "TAR:${a%%:*}" ;; esac; done; exit 0 ;;
    cp)
        [ -n "${STUB_NO_RDB:-}" ] && { echo "Error: No such container:path" >&2; exit 1; }
        d="$(mktemp -d)"; echo RDBDATA >"$d/dump.rdb"; tar -C "$d" -cf - dump.rdb; rm -rf "$d"; exit 0 ;;
    exec)
        case "$*" in
            *mariadb-dump*)
                # Runs the client picker the engine sends (`sh -c`) against a container that has only
                # the binaries of $STUB_CLIENT: MariaDB 11 has `mariadb-dump`, MySQL has `mysqldump`.
                while [ "$1" != sh ]; do shift; done
                [[ "$3" == *"exec timeout"* ]] && shift 4  # the in-container time limit wrapper
                exec env PATH="$STUB_CLIENTS/${STUB_CLIENT:-none}" /bin/sh "${@:2}" ;;
            *python3*) while [ "$1" != python3 ]; do shift; done; shift; exec python3 "$@" ;;
            *printenv*) echo "${STUB_PG_USER:-appuser}"; exit 0 ;;
            *pg_dumpall*) [[ "$*" == *"_ appuser"* ]] || { echo 'pg_dumpall: role does not exist' >&2; exit 1; }
                          # A PGHOST inherited from the container environment makes the dump log in over TCP.
                          if [ -n "${STUB_PGHOST:-}" ] && [[ "$*" != *"unset PGHOST"* ]]; then echo "fe_sendauth: no password supplied" >&2; exit 1; fi
                          # A server that asks for a password even locally needs the container's POSTGRES_PASSWORD.
                          if [ -n "${STUB_PG_PASSWORD_AUTH:-}" ] && [[ "$*" != *'POSTGRES_PASSWORD'* ]]; then echo "fe_sendauth: no password supplied" >&2; exit 1; fi
                          echo "CREATE TABLE t (id int);"; exit 0 ;;
            *"CONFIG GET"*) printf '%b' "${STUB_VALKEY_CONFIG:-}"; exit 0 ;;
            *"valkey-cli SAVE"*) if [ -n "${STUB_SAVE_FAIL:-}" ]; then echo "NOAUTH Authentication required."; else echo OK; fi; exit 0 ;;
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
"$ROOT/tools/bin/uv" run --locked --project "$ROOT" python - "$T1" <<'PY' | sed "s#/etc/restic/env#$WORK/env#g; s#/run/hardened-backup.lock#$WORK/backup.lock#g" >"$WORK/tier1.sh"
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

# Tier1 finds a pgvector database, and reaches PostgreSQL servers that ask for a password or inherit PGHOST.
t1 "a pgvector database is found and dumped" ok no STUB_PGVECTOR=1
grep -q 'tier1,postgresql,vecdb' "$WORK/repo/backup-log" || { echo "FAIL - the pgvector container was not stored"; fail=1; }
t1 "a dump survives a PGHOST inherited from the container" ok no STUB_PGHOST=1
t1 "a server that asks for a password locally is dumped with the container's own password" ok no STUB_PG_PASSWORD_AUTH=1
t1 "a database Tier1 does not know is reported, not silent" ok no STUB_MONGO=1
grep -q "NOTE: 'docs'" "$WORK/out" || { echo "FAIL - an unsupported database image was not reported"; fail=1; }
t1 "a failed Valkey SAVE is reported in the log" ok no STUB_SAVE_FAIL=1 STUB_VALKEY_CONFIG='save\n3600 1\nappendonly\nno\n'
grep -q 'SAVE did not answer OK' "$WORK/out" || { echo "FAIL - a failed SAVE was swallowed"; fail=1; }
t1 "a Valkey dump the container user cannot read is still stored (read through the daemon)" ok no STUB_VALKEY_CONFIG='save\n3600 1\nappendonly\nno\n'
grep -q 'RDBDATA' "$WORK/repo/snapshot" || { echo "FAIL - the Valkey dump was not stored"; fail=1; }

# Volumes: several mounts on one container, a file only its owner can read, and every failure mode.
QL="$WORK/quiesce.sh"
"$ROOT/tools/bin/uv" run --locked --project "$ROOT" python -I - "$ROOT/roles/L6_runtime/backup/tasks/quiesce.yml" "$QL" <<'PY'
import sys, yaml, jinja2
task = yaml.safe_load(open(sys.argv[1]))[0]
open(sys.argv[2], "w").write(jinja2.Template(task["ansible.builtin.copy"]["content"], keep_trailing_newline=True).render(backup_tar_image="stub"))
PY
VOLS='{"volumes": [{"mount_path": "/export"}, {"mount_path": "/config", "consistency": "quiesce"}]}'
QUIESCE_LIB="$QL" engine vols "$VOLS"
MOUNTS=$'vol_a /export\nvol_b /config'
vrun() { # vrun <label> <ok|fail> <snapshots expected in backup-log> [env...]
    local label="$1" want="$2" count="$3" rc n; shift 3
    rm -rf "$WORK/repo"; mkdir -p "$WORK/repo"
    env PATH="$WORK/bin:$PATH" STUB_REPO="$WORK/repo" "$@" bash "$WORK/vols.sh" >"$WORK/out" 2>&1
    rc=$?
    n=$([ -e "$WORK/repo/backup-log" ] && wc -l <"$WORK/repo/backup-log" || echo 0)
    if { [ "$want" = ok ] && [ "$rc" -ne 0 ]; } || { [ "$want" = fail ] && [ "$rc" -eq 0 ]; } || [ "$n" -ne "$count" ]; then
        echo "FAIL - $label (exit $rc, $n snapshot(s), wanted $want and $count)"; sed 's/^/       /' "$WORK/out"; fail=1
    else
        echo "ok   - $label"
    fi
}
vrun "every declared volume of a container with several mounts is stored" ok 2 STUB_MOUNTS="$MOUNTS"
for v in vol_a vol_b; do
    grep -q "testapp_${v}_" "$WORK/repo/backup-log" || { echo "FAIL - volume $v was not stored under its own name"; fail=1; }
done
vrun "a volume behind a file only its owner can read is stored" ok 2 STUB_MOUNTS="$MOUNTS" STUB_RESTRICTED=1
vrun "a declared volume that is not mounted fails the run, the others are still stored" fail 1 STUB_MOUNTS=$'vol_a /export'
grep -q 'NOT backed up' "$WORK/out" || { echo "FAIL - the skipped volume was not reported as not backed up"; fail=1; }
vrun "a bind mount is not taken for a volume" fail 1 STUB_MOUNTS=$' /config\nvol_a /export'
vrun "a failing tar fails the run" fail 1 STUB_MOUNTS="$MOUNTS" STUB_TAR_FAIL=1
[ ! -e "$WORK/repo/snapshot" ] || { echo "FAIL - a failed tar was kept as a snapshot"; fail=1; }
QUIESCE_LIB="$QL" engine vols '{"volumes": [{"mount_path": "/config", "consistency": "quiesce"}]}'
vrun "a failing quiesced tar fails the run" fail 1 STUB_MOUNTS="$MOUNTS" STUB_TAR_FAIL=1
[ ! -e "$WORK/repo/snapshot" ] || { echo "FAIL - a failed quiesced tar was kept as a snapshot"; fail=1; }
[ "$(grep -c . "$WORK/repo/pause-log" 2>/dev/null)" = 2 ] && [ "$(tail -1 "$WORK/repo/pause-log")" = unpause ] \
    || { echo "FAIL - a failed quiesced tar did not leave the container unpaused"; fail=1; }
# A refused pause (already paused by someone else) leaves the container alone; an interrupted one may
# still have paused it.
vrun "a refused pause fails the run" fail 0 STUB_MOUNTS="$MOUNTS" STUB_PAUSE_FAIL=1
[ "$(grep -cx unpause "$WORK/repo/pause-log")" = 0 ] || { echo "FAIL - a refused pause was followed by an unpause"; fail=1; }
vrun "an interrupted pause fails the run" fail 0 STUB_MOUNTS="$MOUNTS" STUB_PAUSE_KILL=1
[ "$(tail -1 "$WORK/repo/pause-log")" = unpause ] || { echo "FAIL - an interrupted pause was not followed by an unpause"; fail=1; }
# Stopping a unit waits for the unpause instead of killing the runner after the default 90 seconds.
grep -qx 'TimeoutStopSec=600' "$ROOT/roles/L6_runtime/backup/templates/backup-engine.service.j2" \
    || { echo "FAIL - the engine unit has no stop timeout"; fail=1; }

# The deploy-time inspect uses the same --format: one entry per line and a closed {{range}}.
RESOLVE="$ROOT/roles/L6_runtime/backup/tasks/resolve.yml"
grep -F -- '{{range .Mounts}}' "$RESOLVE" | grep -qF '{{end}}' || { echo "FAIL - resolve.yml: the {{range}} is not closed"; fail=1; }
grep -F -- '{{range .Mounts}}' "$RESOLVE" | grep -qF '{{"\n"}}' || { echo "FAIL - resolve.yml: mounts are not one per line"; fail=1; }

# Failures must reach someone: Tier1 raises the failure alert, the engine installs the notifier, and a single
# message argument is sent as it is.
grep -q '^OnFailure=backup-engine-failed@%n.service' "$ROOT/roles/L6_runtime/backup/templates/backup-tier1.service.j2" \
    || { echo "FAIL - a failed Tier1 run raises no alert"; fail=1; }
grep -q 'notify-telegram.sh' "$ROOT/roles/L6_runtime/backup/tasks/engine.yml" \
    || { echo "FAIL - the engine does not install the notifier"; fail=1; }
cat >"$WORK/bin/curl" <<'S'
#!/usr/bin/env bash
printf '%s\n' "$@" >"$STUB_REPO/curl-args"
S
chmod +x "$WORK/bin/curl"
printf 'TELEGRAM_BOT_TOKEN=t\nTELEGRAM_CHAT_ID=1\n' >"$WORK/env"
sed "s#/etc/restic/env#$WORK/env#" "$ROOT/roles/L6_runtime/backup/files/notify-telegram.sh" >"$WORK/notify.sh"
rm -rf "$WORK/repo"; mkdir -p "$WORK/repo"
env PATH="$WORK/bin:$PATH" STUB_REPO="$WORK/repo" bash "$WORK/notify.sh" "backup failed on host1: unit.service" >/dev/null 2>&1
grep -q 'text=❌ backup failed on host1: unit.service' "$WORK/repo/curl-args" || { echo "FAIL - a single-message alert was not sent as the message"; fail=1; }
env PATH="$WORK/bin:$PATH" STUB_REPO="$WORK/repo" bash "$WORK/notify.sh" host1 OK 3 >/dev/null 2>&1
grep -q 'volumes: OK (3 snapshots)' "$WORK/repo/curl-args" || { echo "FAIL - the three-argument summary changed"; fail=1; }
: >"$WORK/env"

# MySQL and MariaDB: the dump client depends on the image (MariaDB 11 has no mysqldump), the default account
# is root, and a dump that fails midway or an engine nobody can run never looks like a success.
mkdir -p "$WORK/clients/mariadb" "$WORK/clients/mysql" "$WORK/clients/none"
# shellcheck disable=SC2016 # the fake client expands its own variables when it runs
for c in mariadb:mariadb-dump mysql:mysqldump; do
    printf '#!/bin/sh\n[ -n "${STUB_DUMP_FAIL:-}" ] && { echo "-- partial dump"; echo "dump: Got error" >&2; exit 2; }\n[ -z "${STUB_EXPECT_PWD:-}" ] || [ -n "${MYSQL_PWD:-}" ] || { echo "Access denied" >&2; exit 1; }\necho "-- $0 $*"\necho "CREATE TABLE t (id int);"\n' >"$WORK/clients/${c%%:*}/${c#*:}"
    chmod +x "$WORK/clients/${c%%:*}/${c#*:}"
done
MY='{"method": "mysqldump", "db_type": "mysql", "db_container": "testdb", "db_name": "appdb"}'
engine mysql "$MY"
ENGINE=mysql run "a MariaDB 11 container is dumped with mariadb-dump" ok STUB_CLIENTS="$WORK/clients" STUB_CLIENT=mariadb
gunzip -c "$WORK/repo/snapshot" 2>/dev/null | grep -q -- '-- .*/mariadb-dump .*--single-transaction -u root appdb' \
    || { echo "FAIL - mariadb-dump was not called as root with --single-transaction"; fail=1; }
ENGINE=mysql run "a MySQL container is dumped with mysqldump" ok STUB_CLIENTS="$WORK/clients" STUB_CLIENT=mysql
gunzip -c "$WORK/repo/snapshot" 2>/dev/null | grep -q -- '-- .*/mysqldump ' || { echo "FAIL - mysqldump was not used"; fail=1; }
ENGINE=mysql run "the password variable reaches the MySQL dump" ok STUB_CLIENTS="$WORK/clients" STUB_CLIENT=mariadb MYSQL_PWD=secret STUB_EXPECT_PWD=1
ENGINE=mysql run "a container with no dump client fails the run and stores no snapshot" fail STUB_CLIENTS="$WORK/clients" STUB_CLIENT=none
ENGINE=mysql run "a MySQL dump that fails midway fails the run and stores no snapshot" fail STUB_CLIENTS="$WORK/clients" STUB_CLIENT=mariadb STUB_DUMP_FAIL=1
engine mysqlalias '{"db_type": "mysql", "db_container": "testdb", "db_name": "appdb", "db_user": "backup"}'
ENGINE=mysqlalias run "a profile with only db_type mysql is dumped, as the declared user" ok STUB_CLIENTS="$WORK/clients" STUB_CLIENT=mariadb
gunzip -c "$WORK/repo/snapshot" 2>/dev/null | grep -q -- '-u backup appdb' || { echo "FAIL - the declared db_user was not used"; fail=1; }
engine unknown '{"method": "oracle", "db_type": "postgres", "db_container": "testdb", "db_name": "appdb"}'
ENGINE=unknown run "an engine the runner cannot dump fails the run" fail
grep -q 'NOT backed up' "$WORK/out" || { echo "FAIL - the unsupported engine was not reported"; fail=1; }

# Stopping the unit cannot stop a process inside a container, so every dump carries its own limit there.
grep -q 'exec timeout 21600 "$@"' "$WORK/engine.sh" || { echo "FAIL - database dumps have no limit inside the container"; fail=1; }

grep -q 'exec timeout {{ backup_run_timeout_seconds | default(21600) }} pg_dumpall' "$ROOT/roles/L6_runtime/backup/templates/backup-tier1.sh.j2" \
    || { echo "FAIL - the Tier1 dump has no limit inside the container"; fail=1; }

[ "$fail" -eq 0 ] && echo ok
exit "$fail"
