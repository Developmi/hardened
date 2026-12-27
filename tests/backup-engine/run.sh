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

render() {
    "$ROOT/tools/bin/uv" run --locked --project "$ROOT" python - "$TEMPLATE" <<'PY'
import sys, jinja2
tpl = jinja2.Template(open(sys.argv[1]).read(), keep_trailing_newline=True)
print(tpl.render(
    _app_name="testapp",
    _p={"backup": {"method": "pg_dump", "db_type": "postgres", "db_container": "testdb",
                   "db_user": "appuser", "db_name": "appdb", "db_auth": "socket"}},
    restic_appdata_repo_url="local:repo",
    backup_engine_quiesce_lib="/nonexistent",
    backup_tar_image="stub",
))
PY
}
render | sed "s#/etc/restic/env#$WORK/env#g" >"$WORK/engine.sh"
: >"$WORK/env"

cat >"$WORK/bin/docker" <<'S'
#!/usr/bin/env bash
case "$1" in
    inspect) exit 0 ;;
    exec)
        case "$*" in
            *pg_dump*) if [ -n "${STUB_EXPECT_PWD:-}" ] && [[ "$*" != *"-e PGPASSWORD"* ]]; then echo "credential not forwarded" >&2; exit 1; fi
                       if [ -n "${STUB_DUMP_FAIL:-}" ]; then echo "pg_dump: role does not exist" >&2; exit 1; fi
                       echo "CREATE TABLE t (id int);" ;;
        esac ;;
esac
S
cat >"$WORK/bin/restic" <<'S'
#!/usr/bin/env bash
# Stored data lands in $STUB_REPO/snapshot only when the data source succeeds, like restic.
[ "$1" = backup ] || exit 0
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
    env PATH="$WORK/bin:$PATH" STUB_REPO="$WORK/repo" "$@" bash "$WORK/engine.sh" >"$WORK/out" 2>&1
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

[ "$fail" -eq 0 ] && echo ok
exit "$fail"
