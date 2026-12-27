#!/usr/bin/env bash
# Self-test for roles/L6_runtime/backup/files/restic-backup-volumes.sh.
# Runs the real script against stubbed restic/tar and a temporary config, and
# checks that a backup which did not really happen is never reported as success.
set -uo pipefail

SCRIPT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/roles/L6_runtime/backup/files/restic-backup-volumes.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/bin" "$WORK/data"
echo hello >"$WORK/data/file"

cat >"$WORK/bin/restic" <<'S'
#!/usr/bin/env bash
case "$1" in
    backup) cat >"${STUB_CAPTURE:-/dev/null}"; exit "${STUB_BACKUP_EXIT:-0}" ;;
    forget) exit "${STUB_FORGET_EXIT:-0}" ;;
esac
S
chmod +x "$WORK/bin/restic"
printf 'RESTIC_CACHE_DIR=%s/cache\n' "$WORK" >"$WORK/env"

fail=0
# run <name> <expected: 0|nonzero> [VAR=value ...]
run() {
    local name=$1 want=$2 rc
    shift 2
    env PATH="$WORK/bin:$PATH" RESTIC_ENV_FILE="$WORK/env" RESTIC_PATHS_CONF="$WORK/paths.conf" "$@" \
        bash "$SCRIPT" >"$WORK/out" 2>&1
    rc=$?
    if { [ "$want" = 0 ] && [ "$rc" -eq 0 ]; } || { [ "$want" = nonzero ] && [ "$rc" -ne 0 ]; }; then
        echo "ok   - $name"
    else
        echo "FAIL - $name (exit $rc, wanted $want)"
        sed 's/^/       /' "$WORK/out"
        fail=1
    fi
}

printf '%s/data\n' "$WORK" >"$WORK/paths.conf"
run "backs up an existing path" 0
run "restic backup failure fails the run" nonzero STUB_BACKUP_EXIT=1
run "a failing forget does not fail the run" 0 STUB_FORGET_EXIT=1

# The apps machinery keeps its deploy key (no .key suffix) in /etc/hardened-apps: it must stay out of the archive.
mkdir -p "$WORK/data/hardened-apps"
echo k >"$WORK/data/hardened-apps/deploy_key"; echo n >"$WORK/data/hardened-apps/known_hosts"
run "archive is written for the exclusion check" 0 STUB_CAPTURE="$WORK/archive.tgz"
if tar tzf "$WORK/archive.tgz" | grep -q hardened-apps; then echo "FAIL - hardened-apps is in the archive"; fail=1; else echo "ok   - hardened-apps stays out of the archive"; fi
tar tzf "$WORK/archive.tgz" | grep -q '/file$' || { echo "FAIL - ordinary files must still be archived"; fail=1; }

rm "$WORK/paths.conf"
run "missing config means nothing was backed up" nonzero

printf '# only a comment\n%s/gone\n' "$WORK" >"$WORK/paths.conf"
run "no usable path means nothing was backed up" nonzero

printf '%s/data\n' "$WORK" >"$WORK/paths.conf"
printf '#!/usr/bin/env bash\nexit 2\n' >"$WORK/bin/tar"
chmod +x "$WORK/bin/tar"
run "a fatal tar error fails the run even when restic accepts the stream" nonzero

exit "$fail"
