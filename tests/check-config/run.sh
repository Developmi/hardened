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
ENVX=()
check() { # name expected-exit
    env SOPS="$ROOT/tools/bin/sops" "${ENVX[@]}" bash "$ROOT/scripts/check-config.sh" "$WORK" >"$WORK/out" 2>&1
    rc=$?
    if { [ "$2" = 0 ] && [ "$rc" -eq 0 ]; } || { [ "$2" = nonzero ] && [ "$rc" -ne 0 ]; }; then echo "ok   - $1"
    else echo "FAIL - $1 (exit $rc)"; sed 's/^/       /' "$WORK/out"; fail=1; fi
}
check "a configuration without duplicated keys passes" 0
printf 'env:\n  PAGE_BASE: https://example.test/new\n  OTHER: x\n  PAGE_BASE: https://example.test/old\n' >"$WORK/hosts/dup.yml"
check "a duplicated key in hosts/ is refused" nonzero
grep -q 'hosts/dup.yml' "$WORK/out" || { echo "FAIL - the refusal does not name the file"; fail=1; }
grep -q 'PAGE_BASE' "$WORK/out" || { echo "FAIL - the refusal does not name the key"; fail=1; }
rm "$WORK/hosts/dup.yml"
printf 'a: 1\na: 2\n' >"$WORK/hosts/dup.yaml"
check "a duplicated key in a .yaml file is refused" nonzero
rm "$WORK/hosts/dup.yaml"
mkdir -p "$WORK/hardened/inner"; printf 'a: 1\na: 2\n' >"$WORK/hardened/inner/dup.yml"
check "the hardened submodule is not checked" 0
ENVX=(UV_BIN=/nonexistent)
check "a check that could not run is a failure, not a pass" nonzero
ENVX=()
printf 'a: [\n' >"$WORK/hosts/broken.yml"
check "a YAML syntax error is refused" nonzero
exit "$fail"
