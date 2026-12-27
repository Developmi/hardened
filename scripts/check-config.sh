#!/usr/bin/env bash
# check-config.sh - Refuse a private configuration directory that would leak or drift.
#   1. every *.sops.* file (except *.example) is SOPS-encrypted;
#   2. no private key material or plaintext secret staging files are present;
#   3. .sops.yaml exists and carries no placeholder recipient;
#   4. no plain YAML file repeats a key (YAML keeps the last one, so an added line can be silently overridden);
#   5. every host that sets its own `restic_r2_bucket` (inventory/host_vars/<host>.yml) has a bucket no other
#      host uses, and a SOPS file next to it (<host>.sops.yml) that holds the bucket's own credentials
#      (only key names are read, never values);
#   6. warns when the hardened version pinned by the private repository (git submodule
#      "hardened") differs from this checkout (errors with STRICT_VERSION=1).
# Usage: scripts/check-config.sh /path/to/private-repo
set -uo pipefail

CONFIG="${1:-}"
[ -n "$CONFIG" ] && [ -d "$CONFIG" ] || { echo "usage: $0 /path/to/private-repo" >&2; exit 2; }
SOPS="${SOPS:-$(dirname "$0")/../tools/bin/sops}"
[ -x "$SOPS" ] || SOPS="$(command -v sops || true)"
[ -n "$SOPS" ] || { echo "check-config: sops not found (run make tools)" >&2; exit 2; }

rc=0
fail() { echo "HIGH: $*"; rc=1; }

while IFS= read -r f; do
    if "$SOPS" filestatus "$f" 2>/dev/null | grep -Eq '"encrypted":[[:space:]]*true'; then
        echo "encrypted  ${f#"$CONFIG"/}"
    else
        fail "${f#"$CONFIG"/} is a *.sops.* file but is not SOPS encrypted"
    fi
done < <(find "$CONFIG" -path "$CONFIG/.git" -prune -o -path '*/hardened/*' -prune -o -type f -name '*.sops.*' ! -name '*.example' ! -name '.sops.yaml' -print | sort)

while IFS= read -r f; do
    fail "${f#"$CONFIG"/} looks like key material or a decrypted staging file"
done < <(find "$CONFIG" -path "$CONFIG/.git" -prune -o -path '*/hardened/*' -prune -o -type f \
    \( -name '*.key' -o -name '*.plaintext' -o -name '*.dec' -o -name 'keys.txt' -o -name '.vault-pass*' \) -print | sort)

if grep -rlE 'AGE-SECRET-KEY-|BEGIN [A-Z ]*PRIVATE KEY' --exclude-dir=.git --exclude-dir=hardened --exclude='*.sops.*' "$CONFIG" 2>/dev/null | grep -q .; then
    grep -rlE 'AGE-SECRET-KEY-|BEGIN [A-Z ]*PRIVATE KEY' --exclude-dir=.git --exclude-dir=hardened --exclude='*.sops.*' "$CONFIG" | while IFS= read -r f; do
        echo "HIGH: ${f#"$CONFIG"/} contains private key material"
    done
    rc=1
fi

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
UV_BIN="${UV_BIN:-$ROOT/tools/bin/uv}"
dup_files=()
while IFS= read -r -d '' f; do dup_files+=("$f"); done < <(find "$CONFIG" -path "$CONFIG/.git" -prune -o -path "$CONFIG/hardened" -prune -o -type f \
    \( -name '*.yml' -o -name '*.yaml' \) ! -name '*.sops.*' ! -name '.sops.yaml' -print0 | sort -z)
if [ "${#dup_files[@]}" -gt 0 ]; then
    # Any non-zero exit is a failure: yamllint found a repeated key or a syntax error, or it did not run at all.
    if ! yl=$("$UV_BIN" run --locked --project "$ROOT" yamllint -d '{rules: {key-duplicates: enable}}' -f parsable "${dup_files[@]}" 2>&1); then
        while IFS= read -r l; do [ -n "$l" ] && fail "yaml check: ${l#"$CONFIG"/}"; done <<<"$yl"
        [ -n "$yl" ] || fail "yaml check: yamllint failed without output"
    fi
fi

HV="$CONFIG/inventory/host_vars"
declare -A bucket_owner=()
for f in "$HV"/*.yml; do
    [ -f "$f" ] || continue
    case "$f" in *.sops.yml) continue ;; esac
    host=$(basename "$f" .yml)
    b=$(sed -n 's/^restic_r2_bucket:[[:space:]]*\([^[:space:]#]*\).*/\1/p' "$f" | tr -d "\"'")
    [ -n "$b" ] || continue
    if [ -n "${bucket_owner[$b]:-}" ]; then
        fail "hosts ${bucket_owner[$b]} and $host share the backup bucket '$b': each host needs its own"
    fi
    bucket_owner[$b]=$host
    sf="$HV/$host.sops.yml"
    if [ ! -f "$sf" ]; then
        fail "host $host sets its own backup bucket but inventory/host_vars/$host.sops.yml does not exist"
        continue
    fi
    for k in restic_r2_access_key_id restic_r2_secret_access_key; do
        grep -q "^$k:" "$sf" || fail "inventory/host_vars/$host.sops.yml has no $k: a host with its own bucket needs its own credentials"
    done
done

if [ ! -f "$CONFIG/.sops.yaml" ]; then
    fail ".sops.yaml is missing in the private repository"
elif ! grep -qE '^[^#]*age1[0-9a-z]{58}' "$CONFIG/.sops.yaml"; then
    fail ".sops.yaml has no real age recipient (placeholder or empty)"
fi

if [ -d "$CONFIG/.git" ] && pinned=$(git -C "$CONFIG" ls-tree HEAD hardened 2>/dev/null | awk '$2=="commit"{print $3}') && [ -n "$pinned" ]; then
    here=$(git -C "$(dirname "$0")/.." rev-parse HEAD 2>/dev/null || true)
    if [ "$pinned" != "$here" ]; then
        msg="private repository pins hardened ${pinned:0:12}, this checkout is ${here:0:12}"
        if [ "${STRICT_VERSION:-0}" = 1 ]; then fail "$msg"; else echo "WARNING: $msg"; fi
    else
        echo "version    hardened ${here:0:12} matches the private repository pin"
    fi
fi

[ $rc = 0 ] && echo "check-config: ok"
exit $rc
