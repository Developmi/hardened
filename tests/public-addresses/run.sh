#!/usr/bin/env bash
# Self-test for the public-address check: bare addresses outside the placeholder ranges fail,
# placeholders and ranges pass, and the repository itself is clean.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
fail=0
run() { "$ROOT/tools/bin/uv" run --locked --project "$ROOT" python "$ROOT/scripts/check_public_addresses.py" "$1"; }
case_() { # name expected-rc file-content
    local d="$WORK/$1"
    mkdir -p "$d" && git -C "$d" init -q && printf '%s\n' "$3" >"$d/f.txt" && git -C "$d" add f.txt
    run "$d" >/dev/null 2>&1
    local rc=$?
    if [ "$rc" -eq "$2" ]; then echo "ok: $1"; else echo "FAIL: $1 (rc=$rc, want $2)"; fail=1; fi
}
case_ documentation-and-private 0 "ansible_host=203.0.113.10 gw=10.0.0.1 ts=100.64.0.7 net=198.51.100.0/24"
case_ range-notation 0 "allow 173.245.48.0/20 and 100.64.0.0/10"
case_ public-host 1 "web ansible_host=11.22.33.44"
case_ tailnet-host 1 "node ansible_host=100.101.5.6"
case_ second-line 1 $'ok 10.0.0.1\nbad 45.67.89.10'
if run "$ROOT"; then echo "ok: repository is clean"; else echo "FAIL: repository carries bare addresses"; fail=1; fi
exit "$fail"
