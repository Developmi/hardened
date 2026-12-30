#!/usr/bin/env bash
# Self-test for the Cloudflare Authenticated Origin Pulls CA: a clean checkout carries the official CA, and
# scripts/check-origin-pull-ca.sh refuses a missing file, a placeholder, a wrong CA and an expired one.
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 1
CA=roles/L4_networking/caddy/files/cloudflare-origin-pull-ca.pem
CHECK=scripts/check-origin-pull-ca.sh
tmp=$(mktemp -d) || exit 1
trap 'rm -rf "$tmp"' EXIT
fail=0
ok() { local d="$1"; shift; if "$@" >"$tmp/out" 2>&1; then echo "ok: $d"; else echo "FAIL: $d"; sed 's/^/    /' "$tmp/out"; fail=1; fi; }
refused() { local d="$1" msg="$2"; shift 2; if "$@" >"$tmp/out" 2>&1; then echo "FAIL: $d (accepted)"; fail=1
    elif grep -q "$msg" "$tmp/out"; then echo "ok: $d"; else echo "FAIL: $d (no message '$msg')"; sed 's/^/    /' "$tmp/out"; fail=1; fi; }

ok "the CA is tracked, so a clean checkout has it" git ls-files --error-unmatch "$CA"
ok "the CA is not ignored" bash -c "! git check-ignore -q '$CA'"
ok "the tracked CA passes the check" "$CHECK" "$CA"

refused "a missing file is refused" "not found" "$CHECK" "$tmp/none.pem"
printf -- '-----BEGIN CERTIFICATE-----\nREPLACE_ME_WITH_REAL_CLOUDFLARE_ORIGIN_PULL_CA_PEM\n-----END CERTIFICATE-----\n' >"$tmp/placeholder.pem"
refused "a placeholder is refused" "placeholder" "$CHECK" "$tmp/placeholder.pem"
: >"$tmp/empty.pem"
refused "an empty file is refused" "not a PEM certificate" "$CHECK" "$tmp/empty.pem"

openssl req -x509 -newkey rsa:2048 -nodes -keyout "$tmp/k.pem" -out "$tmp/other.pem" -days 30 -subj '/CN=other' 2>/dev/null
refused "another CA is refused" "Authenticated Origin Pulls CA" "$CHECK" "$tmp/other.pem"
openssl x509 -in "$tmp/other.pem" -noout -fingerprint -sha256 >"$tmp/fp"
fp=$(sed 's/.*=//' "$tmp/fp")
ok "the pinned fingerprint can be overridden (self-test only)" env ORIGIN_PULL_CA_MIN_DAYS=1 "$CHECK" "$tmp/other.pem" "$fp"

openssl req -x509 -newkey rsa:2048 -nodes -keyout "$tmp/k2.pem" -out "$tmp/exp.pem" -days 1 -subj '/CN=old' 2>/dev/null
refused "a certificate that expires within the margin is refused" "expire" \
    env ORIGIN_PULL_CA_MIN_DAYS=30 "$CHECK" "$tmp/exp.pem" "$(openssl x509 -in "$tmp/exp.pem" -noout -fingerprint -sha256 | sed 's/.*=//')"

exit "$fail"
