#!/usr/bin/env bash
# Runs the real engine template against real MariaDB 11, older MariaDB and MySQL containers: the dump
# client differs between images (MariaDB 11 ships `mariadb-dump` and no `mysqldump`), and a stubbed
# docker cannot tell. Needs a Docker daemon and network access to pull the images; the unit-style
# checks of the same engine run without Docker in tests/backup-engine/run.sh.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TEMPLATE="$ROOT/roles/L6_runtime/backup/templates/backup-engine.sh.j2"
WORK="$(mktemp -d)"
CONTAINER="engine-test-$$"
trap 'docker rm -f "$CONTAINER" >/dev/null 2>&1; rm -rf "$WORK"' EXIT
mkdir -p "$WORK/bin" "$WORK/repo"

# The MariaDB 11 image is the one the mariadb app pins, so the test follows that pin.
MARIADB_11="$(grep -o 'mariadb:11[^}]*' "$ROOT/apps/mariadb/docker-compose.yml" | head -1)"
[ -n "$MARIADB_11" ] || { echo "FAIL - no MariaDB 11 image pinned in apps/mariadb/docker-compose.yml"; exit 1; }
IMAGES=("$MARIADB_11" "mariadb:10.11" "mysql:8.4")

"$ROOT/tools/bin/uv" run --locked --project "$ROOT" python -I - "$TEMPLATE" "$CONTAINER" <<'PY' \
    | sed "s#/etc/restic/env#$WORK/env#g; s#/etc/restic/db-testapp.env#$WORK/db.env#g; s#/run/hardened-backup.lock#$WORK/backup.lock#g" >"$WORK/engine.sh"
import sys, json, jinja2
tpl = jinja2.Template(open(sys.argv[1]).read(), keep_trailing_newline=True)
print(tpl.render(
    _app_name="testapp",
    _p={"backup": {"method": "mysqldump", "db_type": "mysql", "db_container": sys.argv[2], "db_name": "appdb"}},
    restic_appdata_repo_url="local:repo",
    backup_engine_quiesce_lib="/nonexistent",
    backup_tar_image="stub",
))
PY
: >"$WORK/env"

# A restic that behaves like restic for `--stdin-from-command`: nothing is stored when the command fails.
cat >"$WORK/bin/restic" <<'S'
#!/usr/bin/env bash
[ "$1" = backup ] || exit 0
shift
while [ "$#" -gt 0 ] && [ "$1" != -- ]; do shift; done
shift
"$@" >"$STUB_REPO/data" || exit 1
cp "$STUB_REPO/data" "$STUB_REPO/snapshot"
S
chmod +x "$WORK/bin/restic"

fail=0
for image in "${IMAGES[@]}"; do
    docker rm -f "$CONTAINER" >/dev/null 2>&1
    pw="$(od -An -N12 -tx1 /dev/urandom | tr -d ' \n')"
    if ! docker run -d --name "$CONTAINER" -e MARIADB_ROOT_PASSWORD="$pw" -e MYSQL_ROOT_PASSWORD="$pw" "$image" >/dev/null; then
        echo "FAIL - $image: the container did not start"; fail=1; continue
    fi
    cli='if command -v mariadb >/dev/null 2>&1; then exec mariadb "$@"; else exec mysql "$@"; fi'
    ready=0
    for _ in $(seq 1 60); do
        if docker exec -e MYSQL_PWD="$pw" "$CONTAINER" sh -c "$cli" _ -uroot -h127.0.0.1 -e 'select 1' >/dev/null 2>&1; then ready=1; break; fi
        sleep 2
    done
    [ "$ready" = 1 ] || { echo "FAIL - $image: the server never became ready"; fail=1; continue; }
    docker exec -i -e MYSQL_PWD="$pw" "$CONTAINER" sh -c "$cli" _ -uroot -h127.0.0.1 <<'SQL' || { echo "FAIL - $image: could not seed the database"; fail=1; continue; }
CREATE DATABASE appdb;
CREATE TABLE appdb.t (id INT PRIMARY KEY, note VARCHAR(20)) ENGINE=InnoDB;
INSERT INTO appdb.t VALUES (1, 'sentinel-row');
SQL

    printf 'MYSQL_PWD=%s\n' "$pw" >"$WORK/db.env"
    rm -rf "$WORK/repo"; mkdir -p "$WORK/repo"
    if env PATH="$WORK/bin:$PATH" STUB_REPO="$WORK/repo" bash "$WORK/engine.sh" >"$WORK/out" 2>&1 \
        && gunzip -c "$WORK/repo/snapshot" 2>/dev/null | grep -q 'sentinel-row'; then
        echo "ok   - $image: the dump holds the row"
    else
        echo "FAIL - $image: the dump was not stored or lacks the row"; sed 's/^/       /' "$WORK/out"; fail=1
    fi

    printf 'MYSQL_PWD=wrong-%s\n' "$pw" >"$WORK/db.env"
    rm -rf "$WORK/repo"; mkdir -p "$WORK/repo"
    if env PATH="$WORK/bin:$PATH" STUB_REPO="$WORK/repo" bash "$WORK/engine.sh" >"$WORK/out" 2>&1 || [ -e "$WORK/repo/snapshot" ]; then
        echo "FAIL - $image: a wrong password stored a snapshot or reported success"; fail=1
    else
        echo "ok   - $image: a wrong password fails the run and stores nothing"
    fi
done

[ "$fail" -eq 0 ] && echo ok
exit "$fail"
