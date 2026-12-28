#!/usr/bin/env bash
# Self-test for `make config-init`: the private configuration template lives in one place
# (config-template/), seeding an empty directory yields every file an operator needs, and no
# example file is left behind in the public inventory/ or referenced by a path that does not exist.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
fail=0
check() { # description, command...
    local d="$1"; shift
    if "$@"; then echo "ok: $d"; else echo "FAIL: $d"; fail=1; fi
}

make -C "$ROOT" --no-print-directory config-init HARDENED_CONFIG="$WORK/cfg" >"$WORK/out" 2>&1
check "config-init succeeds" test $? -eq 0

for f in .sops.yaml ansible.cfg local.yml README.md scripts/deploy-tag.sh scripts/seed-secrets.sh \
    inventory/hosts.ini.example inventory/group_vars/all/ingress.yml.example \
    inventory/group_vars/all/secrets.sops.yml.example inventory/group_vars/all/secrets.yml.example \
    hosts/example-host.yml.example apps/example-app/docker-compose.yml.example; do
    check "seeded: $f" test -f "$WORK/cfg/$f"
done
check "seeded: inventory/host_vars directory" test -d "$WORK/cfg/inventory/host_vars"

# Re-running keeps what the operator already edited.
echo "edited" >"$WORK/cfg/inventory/hosts.ini.example"
make -C "$ROOT" --no-print-directory config-init HARDENED_CONFIG="$WORK/cfg" >/dev/null 2>&1
check "re-run keeps existing files" grep -q '^edited$' "$WORK/cfg/inventory/hosts.ini.example"

# The public inventory/ carries no example files; the template is the only copy.
left="$(git -C "$ROOT" ls-files 'inventory/*.example' 'inventory/**/*.example')"
check "no example files tracked under inventory/" test -z "$left"
check "no stale root .sops.yaml.example" test -z "$(git -C "$ROOT" ls-files .sops.yaml.example)"

# Every example path named by the Makefile, setup script or CI must exist.
missing=""
while IFS= read -r p; do
    [ -e "$ROOT/$p" ] || missing="$missing $p"
done < <(grep -hoE '[A-Za-z0-9_./-]+\.example' "$ROOT/Makefile" "$ROOT/scripts/setup.sh" "$ROOT/.github/workflows/test.yml" |
    grep '/' | grep -v '\.env\.example' | sort -u)
check "referenced example paths exist (missing:${missing:- none})" test -z "$missing"

exit "$fail"
