#!/usr/bin/env bash
# Self-test for scripts/check-config.sh: a duplicated key in the private configuration is refused.
# YAML keeps the LAST of two equal keys, so an added line can be silently overridden by an old one.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/hosts"
printf 'creation_rules:\n  - age: age1%s\n' "$(printf 'q%.0s' $(seq 58))" >"$WORK/.sops.yaml"
printf 'env:\n  PAGE_BASE: https://example.test/new\n  OTHER: x\n' >"$WORK/hosts/ok.yml"

fail=0
check() { # name expected-exit
    SOPS="$ROOT/tools/bin/sops" bash "$ROOT/scripts/check-config.sh" "$WORK" >"$WORK/out" 2>&1
    rc=$?
    if { [ "$2" = 0 ] && [ "$rc" -eq 0 ]; } || { [ "$2" = nonzero ] && [ "$rc" -ne 0 ]; }; then echo "ok   - $1"
    else echo "FAIL - $1 (exit $rc)"; sed 's/^/       /' "$WORK/out"; fail=1; fi
}
check "a configuration without duplicated keys passes" 0
printf 'env:\n  PAGE_BASE: https://example.test/new\n  OTHER: x\n  PAGE_BASE: https://example.test/old\n' >"$WORK/hosts/dup.yml"
check "a duplicated key in hosts/ is refused" nonzero
grep -q 'PAGE_BASE' "$WORK/out" || grep -q 'dup.yml' "$WORK/out" || { echo "FAIL - the refusal does not name the file"; fail=1; }
exit "$fail"
