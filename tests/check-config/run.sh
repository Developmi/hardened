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

# Per-host backup buckets: one bucket per host, with that host's own credentials in its own SOPS file.
HV="$WORK/inventory/host_vars"; mkdir -p "$HV"; rm -f "$WORK/hosts/broken.yml"
AGE_PUB=$("$ROOT/tools/bin/age-keygen" 2>/dev/null | sed -n 's/^# public key: //p')
printf 'creation_rules:\n  - age: %s\n' "$AGE_PUB" >"$WORK/.sops.yaml"
host_creds() { # host [extra key=value ...]: an encrypted host file with the two bucket keys
    local h=$1; shift
    printf 'restic_r2_access_key_id: fake-id\nrestic_r2_secret_access_key: fake-secret\n' >"$HV/$h.plain"
    for kv in "$@"; do printf '%s\n' "$kv" >>"$HV/$h.plain"; done
    "$ROOT/tools/bin/sops" --encrypt --age "$AGE_PUB" --input-type yaml --output-type yaml "$HV/$h.plain" >"$HV/$h.sops.yml"; rm "$HV/$h.plain"
}
printf 'restic_r2_bucket: bucket-a\n' >"$HV/host-a.yml"; host_creds host-a
printf 'restic_r2_bucket: bucket-b\n' >"$HV/host-b.yml"; host_creds host-b
check "hosts with their own bucket and credentials pass" 0
printf 'restic_r2_bucket: bucket-a\n' >"$HV/host-b.yml"
check "two hosts sharing a bucket are refused" nonzero
grep -q 'bucket-a' "$WORK/out" || { echo "FAIL - the refusal does not name the bucket"; fail=1; }
printf 'restic_r2_bucket: bucket-b\n' >"$HV/host-b.yml"; rm "$HV/host-b.sops.yml"
check "a host with its own bucket and no SOPS file is refused" nonzero
grep -q 'host-b' "$WORK/out" || { echo "FAIL - the refusal does not name the host"; fail=1; }
printf 'restic_password_host_b: fake\n' >"$HV/host-b.plain"
"$ROOT/tools/bin/sops" --encrypt --age "$AGE_PUB" --input-type yaml --output-type yaml "$HV/host-b.plain" >"$HV/host-b.sops.yml"; rm "$HV/host-b.plain"
check "a host SOPS file without the bucket credentials is refused" nonzero
grep -q 'fake' "$WORK/out" && { echo "FAIL - the output leaks a value"; fail=1; }
exit "$fail"
