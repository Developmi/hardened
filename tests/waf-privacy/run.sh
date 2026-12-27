#!/usr/bin/env bash
# Runs the pinned caddy-waf image against a real 4xx on a token route and proves that the secret
# reaches neither the WAF audit log nor the runtime log, that a request body is never audited, and
# that an attack on another route is still audited with the client IP. The audit rule is the one the
# Caddyfile template renders for caddy_waf_no_audit_paths.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
IMAGE_REF="$(awk -F'"' '/^caddy_image:/ {print $2}' "$ROOT/inventory/group_vars/all/images.yml" | sed 's/:v.*//')"
DIGEST="$(awk -F'"' '/^caddy_image_digest:/ {print $2}' "$ROOT/inventory/group_vars/all/images.yml")"
IMAGE="$IMAGE_REF@$DIGEST"
NAME="waf-privacy-test-$$"
WORK="$(mktemp -d)"
fail=0
trap 'docker rm -f "$NAME" >/dev/null 2>&1; rm -rf "$WORK"' EXIT

if ! grep -q 'SecRule REQUEST_URI "@rx ^(?:{{ _waf_no_audit | join(.|.) }})" "id:1000100,phase:1,pass,nolog,ctl:auditEngine=Off"' \
    "$ROOT/roles/L4_networking/caddy/templates/Caddyfile.j2"; then
    echo "FAIL - the template no longer renders the no-audit rule this test exercises"; exit 1
fi
if grep -nE 'SecAuditLogParts [A-Z]*[CEGI]' "$ROOT"/roles/L4_networking/caddy/templates/Caddyfile.j2 "$ROOT"/roles/L4_networking/caddy/tasks/caddy.yml; then
    echo "FAIL - an audit log part would store request or response bodies"; exit 1
fi

cat >"$WORK/Caddyfile" <<'CF'
{
	admin off
	auto_https off
	order coraza_waf first
	log {
		output stdout
		exclude http.handlers.waf
		format json
	}
}
:8080 {
	coraza_waf {
		directives `
			Include /etc/caddy/coraza.conf
			Include /etc/caddy/owasp-crs/crs-setup.conf
			Include /etc/caddy/owasp-crs/rules/*.conf
			SecRuleEngine On
			SecAuditEngine RelevantOnly
			SecAuditLog /data/logs/coraza-audit.log
			SecAuditLogFormat JSON
			SecAuditLogParts ABDFHKZ
			SecRule REQUEST_URI "@rx ^(?:/v1/confirm/|/v1/unsubscribe/)" "id:1000100,phase:1,pass,nolog,ctl:auditEngine=Off"
		`
	}
	handle /ok {
		respond "ok" 200
	}
	respond "not found" 404
}
CF
docker run -d --name "$NAME" -p 127.0.0.1:0:8080 -v "$WORK/Caddyfile:/etc/caddy/Caddyfile:ro" "$IMAGE" >/dev/null || { echo "FAIL - cannot start $IMAGE"; exit 1; }
PORT="$(docker port "$NAME" 8080/tcp | head -1 | sed 's/.*://')"
for _ in $(seq 20); do curl -s -o /dev/null "http://127.0.0.1:$PORT/ok" && break; sleep 1; done
curl -s -o /dev/null -H "Host: app.example" -H "User-Agent: Mozilla/5.0" -H "Accept: text/html" "http://127.0.0.1:$PORT/ok?visit=NORMALVISIT55"

curl -s -o /dev/null "http://127.0.0.1:$PORT/v1/confirm/SECRETTOKEN123?a=1"
curl -s -o /dev/null -X POST -d 'secretfield=BODYSECRET77' "http://127.0.0.1:$PORT/v1/unsubscribe/SECRETTOKEN456"
curl -s -o /dev/null "http://127.0.0.1:$PORT/v1/confirm/SECRETTOKEN789?q=<script>alert(1)</script>"
curl -s -o /dev/null -X POST -d 'secretfield=BODYSECRET88' "http://127.0.0.1:$PORT/other?q=<script>alert(1)</script>"
sleep 1
docker exec "$NAME" cat /data/logs/coraza-audit.log >"$WORK/audit" 2>/dev/null
docker logs "$NAME" >"$WORK/runtime" 2>&1

for s in SECRETTOKEN123 SECRETTOKEN456 SECRETTOKEN789; do
    for f in audit runtime; do
        if grep -q "$s" "$WORK/$f"; then echo "FAIL - $s reached the $f log"; fail=1; fi
    done
done
for f in audit runtime; do
    if grep -qE 'BODYSECRET(77|88)' "$WORK/$f"; then echo "FAIL - a request body reached the $f log"; fail=1; fi
done
grep -q '"client_ip"' "$WORK/audit" || { echo "FAIL - the audit log lost the client IP"; fail=1; }
grep -q NORMALVISIT55 "$WORK/audit" && { echo "FAIL - a successful request was audited (only relevant ones should be)"; fail=1; }
n="$(grep -c '"uri":"/other' "$WORK/audit")"; [ "$n" -eq 1 ] || { echo "FAIL - expected one audit entry for the attack on /other, got $n"; fail=1; }

[ "$fail" -eq 0 ] && echo "waf-privacy: ok"
exit "$fail"
