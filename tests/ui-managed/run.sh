#!/usr/bin/env bash
# Runs the pinned caddy-waf image with the rendered edge Caddyfile, the role's ui-managed placeholders and
# overlays written the way caddy-waf-ui writes them. Proves that a websocket upgrade, IP rules, the VPN
# restriction, the path allowlist and the versioned ingress settings behave the same on managed sites.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
ROLE="$ROOT/roles/L4_networking/caddy"
REF="$(awk -F'"' '/^caddy_image:/ {print $2}' "$ROOT/inventory/group_vars/all/images.yml" | sed 's/:v.*//')"
DIGEST="$(awk -F'"' '/^caddy_image_digest:/ {print $2}' "$ROOT/inventory/group_vars/all/images.yml")"
IMAGE="${CADDY_IMAGE:-$REF@$DIGEST}"
NAME="ui-managed-test-$$"
WORK="$(mktemp -d)"
fail=0
# shellcheck disable=SC2329 # run by the EXIT trap
cleanup() {
  docker rm -f "$NAME" "$NAME-app" >/dev/null 2>&1
  docker network rm "$NAME" >/dev/null 2>&1
  rm -rf "$WORK"
}
trap cleanup EXIT
check() { local d="$1"; shift; if "$@"; then echo "ok: $d"; else echo "FAIL: $d"; fail=1; fi; }
pb() { (cd "$ROOT" && ANSIBLE_CONFIG="$ROOT/ansible.cfg" timeout 300 "$ROOT/tools/bin/uv" run --locked ansible-playbook -i "$WORK/inv.ini" "$@" -e ansible_become=false 2>&1); }
printf '[muscle]\nlocalhost ansible_connection=local ansible_python_interpreter=/usr/bin/python3\n' >"$WORK/inv.ini"

# ── Catalog: every site is <name>.test ─────────────────────────────────
site() { # site <name> <profile> <extra json>
  printf '{"name":"%s","client":"c","domain":"%s.test","upstream":"app:8080","security_profile":"%s","target_group":"muscle"%s}' "$1" "$1" "$2" "${3:+,$3}"
}
WS='"proxy_headers":{"websocket":true}'
GUARD='"body_guard":{"content_types":["application/json"],"max_size":"1MB"}'
UI='"ui_managed":true'
{
  printf '{"app_base_dir":"%s",' "$WORK"; printf '"caddy_client_ip_headers":["CF-Connecting-IP"],"waf_mode_default":"enforcement","ingress_security_profiles":{"waf":{"import_waf":true},"vpn":{"import_waf":true,"import_vpn_only":true}},"ingress_services":['
  site git-ws waf "$WS"; printf ,
  site git-vpn-ws vpn "$WS"; printf ,
  site git-paths-ws waf "$WS,\"allowed_paths\":[\"/app\",\"/app/*\"]"; printf ,
  site ui-ws waf "$UI,$WS"; printf ,
  site ui-plain waf "$UI,\"waf_no_audit_paths\":[\"/v1/confirm/\"]"; printf ,
  site ui-vpn-ws vpn "$UI,$WS"; printf ,
  site ui-paths-ws waf "$UI,$WS,\"allowed_paths\":[\"/app\",\"/app/*\"]"; printf ,
  site ui-paths waf "$UI,\"allowed_paths\":[\"/app\"]"; printf ,
  site ui-guard-ws waf "$UI,$WS,$GUARD"; printf ,
  site ui-deny-ws waf "$UI,$WS"; printf ,
  site ui-deny-paths waf "$UI,$WS,\"allowed_paths\":[\"/app\"]"; printf ,
  site ui-deny-plain waf "$UI"; printf ,
  site ui-redir-ws waf "$UI,$WS"; printf ,
  site ui-xff waf "$UI,$WS"; printf ,
  site git-plain waf; printf ,
  site git-vpn vpn; printf ,
  site git-limit waf '"rate_limit":{"zone":"limit","events":2,"window":"1m","key":"{client_ip}"}'; printf ,
  site git-vpn-paths vpn '"allowed_paths":["/app"]'
  printf ']}'
} >"$WORK/catalog.json"

cat >"$WORK/render.yml" <<PB
- hosts: localhost
  gather_facts: true
  gather_subset: [min]
  vars_files:
    - $ROOT/inventory/group_vars/all/cloudflare.yml
    - $ROOT/inventory/group_vars/all/main.yml
    - $ROOT/inventory/group_vars/all/images.yml
    - $ROLE/defaults/main.yml
  vars:
    caddy_type: muscle
    caddy_node_id: muscle-1
    caddy_acme_email: user@example.com
    tailscale_subnet: 100.64.0.0/10
    _caddy_effective_uid: "$(id -u)"
    _caddy_effective_gid: "$(id -g)"
  tasks:
    - ansible.builtin.file: {path: "$WORK/ingress/ui-managed", state: directory, mode: "0755"}
    - ansible.builtin.template: {src: $ROLE/templates/Caddyfile.j2, dest: "$WORK/Caddyfile", mode: "0644"}
    - ansible.builtin.include_tasks: $ROLE/tasks/ui_managed.yml
    - ansible.builtin.template: {src: $ROLE/templates/docker-compose.yml.j2, dest: "$WORK/compose.yml", mode: "0644"}
PB
out="$(pb "$WORK/render.yml" -e "@$WORK/catalog.json")" || { echo "$out" | tail -30; echo "FAIL: render"; exit 1; }
OVL="$WORK/ingress/ui-managed"

check "a new placeholder keeps the host's default WAF mode" grep -q 'SecRuleEngine On' "$OVL/waf-ui_ws_test.conf"

# What caddy-waf-ui writes: enforcement WAF block per site, and IP rules.
ui_write_waf() { # ui_write_waf <slug>
  cat >"$OVL/waf-$1.conf" <<CF
# Caddy WAF UI managed - do not edit manually
coraza_waf {
    directives \`
        Include /etc/caddy/coraza.conf
        Include /etc/caddy/owasp-crs/crs-setup.conf
        Include /etc/caddy/owasp-crs/rules/*.conf
        SecRuleEngine On
        Include /etc/caddy/ui-managed/exclusions-$1.conf
        SecAuditEngine RelevantOnly
        SecAuditLog /data/logs/coraza-audit.log
        SecAuditLogFormat JSON
        SecAuditLogParts ABDFHKZ
    \`
}
CF
}
for s in ui_ws ui_plain ui_vpn_ws ui_paths_ws ui_paths ui_guard_ws ui_deny_ws ui_deny_paths ui_deny_plain ui_redir_ws ui_xff; do ui_write_waf "${s}_test"; done
# An allowlist nobody here belongs to: every request to these sites must be dropped.
for s in ui_deny_ws ui_deny_paths ui_deny_plain; do
  printf '@ip_allow_%s_test {\n    not client_ip 192.0.2.1/32\n}\nabort @ip_allow_%s_test\n' "$s" "$s" >"$OVL/ip-rules-${s}_test.conf"
done
# The redirect form of the same block, and a denylist that a forged client address header tries to meet.
printf '@ip_deny_ui_redir_ws_test {\n    client_ip 0.0.0.0/0\n}\nredir @ip_deny_ui_redir_ws_test /blocked 401\n' >"$OVL/ip-rules-ui_redir_ws_test.conf"
printf '@ip_allow_ui_xff_test {\n    not client_ip 192.0.2.7/32\n}\nabort @ip_allow_ui_xff_test\n' >"$OVL/ip-rules-ui_xff_test.conf"

mkdir -p "$WORK/certs/c"
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=test -keyout "$WORK/certs/c/privkey.pem" \
  -out "$WORK/certs/c/fullchain.pem" >/dev/null 2>&1 || { echo "FAIL: openssl"; exit 1; }
cat >"$WORK/app.sh" <<'SH'
#!/bin/sh
upgrade=
while IFS= read -r line; do
  line=$(printf '%s' "$line" | tr -d '\r')
  [ -z "$line" ] && break
  case "$line" in [Uu]pgrade:*websocket*) upgrade=1 ;; esac
done
if [ -n "$upgrade" ]; then
  printf 'HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n'
  exec cat # what the client sends after the handshake comes back
else
  printf 'HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok'
fi
SH
chmod 755 "$WORK" "$WORK/app.sh" "$WORK/certs" "$WORK/certs/c"; chmod 644 "$WORK"/certs/c/*.pem

docker network create "$NAME" >/dev/null || { echo "FAIL: network"; exit 1; }
docker run -d --name "$NAME-app" --network "$NAME" --network-alias app -v "$WORK/app.sh:/app.sh:ro" \
  --entrypoint nc "$IMAGE" -lk -p 8080 -e /app.sh >/dev/null || { echo "FAIL: backend"; exit 1; }
# Extra files the role's compose mounts into the image's rule folder.
mapfile -t RULES < <(sed -n 's/^ *- \(.*:\/etc\/caddy\/owasp-crs\/rules\/.*:ro\)$/\1/p' "$WORK/compose.yml")
GIT_MOUNTS=(); for m in "${RULES[@]}"; do GIT_MOUNTS+=(-v "$m"); done
docker run -d --name "$NAME" --network "$NAME" -p 127.0.0.1:0:443 "${GIT_MOUNTS[@]}" -v "$WORK/Caddyfile:/etc/caddy/Caddyfile:ro" \
  -v "$OVL:/etc/caddy/ui-managed:ro" -v "$WORK/certs:/etc/caddy/certs:ro" "$IMAGE" >/dev/null || { echo "FAIL: caddy"; exit 1; }
PORT="$(docker port "$NAME" 443/tcp | head -1 | sed 's/.*://')"

code() { # code <site> <path> [curl args]  -> HTTP status, 000 when the connection is dropped
  local h="$1.test" p="$2"; shift 2
  curl -ks --http1.1 --max-time 3 -o /dev/null -w '%{http_code}' --resolve "$h:$PORT:127.0.0.1" \
    -A 'Mozilla/5.0' -H 'Accept: */*' "$@" "https://$h:$PORT$p"
}
ws() { code "$1" "${2:-/app}" -H 'Connection: Upgrade' -H 'Upgrade: websocket' -H 'Sec-WebSocket-Version: 13' -H "Sec-WebSocket-Key: $(openssl rand -base64 16)"; }
# shellcheck disable=SC2329 # run through check
is() { local want="$1" got="$2"; [ "$got" = "$want" ] || { echo "  want $want, got $got"; return 1; }; }
for _ in $(seq 30); do [ "$(code git-ws /app)" = 200 ] && break; sleep 1; done
if [ "$(code git-ws /app)" != 200 ]; then docker logs "$NAME" 2>&1 | tail -20; echo "FAIL: caddy did not start"; exit 1; fi

ATTACK='/app?q=%3Cscript%3Ealert(1)%3C/script%3E'
for s in git-ws git-paths-ws ui-ws ui-paths-ws ui-guard-ws; do
  check "$s: websocket upgrade gets 101" is 101 "$(ws "$s")"
  check "$s: plain request is served" is 200 "$(code "$s" /app)"
  check "$s: attack is blocked by the WAF" is 403 "$(code "$s" "$ATTACK")"
done
# The handshake is a request like any other: upgrade headers are no way around the WAF.
cat >"$WORK/echo.py" <<'PY'
import base64, os, socket, ssl, sys
host, port = sys.argv[1], int(sys.argv[2])
key = base64.b64encode(os.urandom(16)).decode()
ctx = ssl._create_unverified_context()
with ctx.wrap_socket(socket.create_connection(("127.0.0.1", port), 3), server_hostname=host) as s:
    s.sendall(f"GET /app HTTP/1.1\r\nHost: {host}\r\nUser-Agent: Mozilla/5.0\r\nAccept: */*\r\nConnection: Upgrade\r\n"
              "Upgrade: websocket\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: {key}\r\n\r\n".encode())
    data = b""
    while b"\r\n\r\n" not in data:
        data += s.recv(4096)
    for n in range(3):
        s.sendall(b"frame-%d\n" % n)
        while b"frame-%d\n" % n not in data:
            data += s.recv(4096) or sys.exit("closed")
PY
for s in git-ws git-paths-ws ui-ws ui-paths-ws ui-guard-ws; do
  check "$s: data flows both ways after the upgrade" timeout 10 python3 -I "$WORK/echo.py" "$s.test" "$PORT"
  check "$s: an attack in the upgrade request is blocked" is 403 "$(ws "$s" "$ATTACK")"
  got="$(code "$s" /app -H 'Connection: Upgrade' -H 'Upgrade: websocket' --data 'q=<script>alert(1)</script>' -H 'Content-Type: application/json')"
  check "$s: a POST dressed as an upgrade is refused ($got)" grep -qE '^(400|403)$' <<<"$got"
done
check "ui-guard-ws: a body type guard also covers upgrade requests" is 415 "$(code ui-guard-ws /app -H 'Connection: Upgrade' -H 'Upgrade: websocket' -H 'Content-Type: text/xml' -d x)"
check "ui-guard-ws: sensitive paths are refused on upgrades" is 403 "$(ws ui-guard-ws /app/x.bak)"
check "ui-plain: attack is blocked by the WAF" is 403 "$(code ui-plain "$ATTACK")"
check "ui-guard-ws: unexpected body type is refused" is 415 "$(code ui-guard-ws /app -H 'Content-Type: text/xml' -d x)"
check "ui-paths: path outside the allowlist is 404" is 404 "$(code ui-paths /other)"
check "ui-paths-ws: path outside the allowlist is 404" is 404 "$(code ui-paths-ws /other)"
check "ui-paths-ws: attack on an allowed path is blocked" is 403 "$(code ui-paths-ws "$ATTACK")"
for s in ui-deny-ws ui-deny-paths ui-deny-plain; do
  check "$s: IP rules drop plain requests" is 000 "$(code "$s" /app)"
  check "$s: IP rules drop websockets" is 000 "$(ws "$s")"
done
for s in git-vpn git-vpn-paths git-vpn-ws ui-vpn-ws; do
  check "$s: outside the VPN, plain requests are dropped" is 000 "$(code "$s" /app)"
  check "$s: outside the VPN, websockets are dropped" is 000 "$(ws "$s")"
done
for s in git-plain git-ws git-paths-ws ui-ws ui-paths-ws; do
  check "$s: sensitive paths are refused" is 403 "$(code "$s" /app/.env)"
  [ "$s" != git-paths-ws ] && [ "$s" != ui-paths-ws ] || check "$s: the refusal comes from the edge, not the backend" is Forbidden "$(curl -ks --max-time 3 --resolve "$s.test:$PORT:127.0.0.1" "https://$s.test:$PORT/app/x.bak")"
done
check "ui-redir-ws: redirect form blocks plain requests" is 401 "$(code ui-redir-ws /app)"
check "ui-redir-ws: redirect form blocks websockets" is 401 "$(ws ui-redir-ws)"
# The peer is not a trusted proxy here, so the headers it sends must not become the client address.
check "ui-xff: forged client address headers are ignored" is 000 \
  "$(code ui-xff /app -H 'X-Forwarded-For: 192.0.2.7' -H 'CF-Connecting-IP: 192.0.2.7')"
# The limit is counted per client address, which a peer outside the trusted proxies cannot choose.
for n in 1 2; do code git-limit /app -H "CF-Connecting-IP: 192.0.2.$n" >/dev/null; done
check "git-limit: a forged client address does not get a new bucket" is 429 "$(code git-limit /app -H 'CF-Connecting-IP: 192.0.2.3')"

# Security headers on served, upgraded, refused and error responses.
headers() { # headers <label> <site> <path> [curl args]
  local label="$1" h="$2.test" p="$3" out; shift 3
  out="$(curl -ks --http1.1 --max-time 3 -D - -o /dev/null --resolve "$h:$PORT:127.0.0.1" -A 'Mozilla/5.0' -H 'Accept: */*' "$@" "https://$h:$PORT$p")"
  for name in Strict-Transport-Security X-Content-Type-Options X-Frame-Options; do
    check "$label response carries $name" grep -qi "^$name:" <<<"$out"
  done
}
for s in git-ws ui-ws; do
  headers "$s normal" "$s" /app
  headers "$s websocket" "$s" /app -H 'Connection: Upgrade' -H 'Upgrade: websocket'
  headers "$s sensitive-path" "$s" /app/x.bak
  headers "$s WAF-blocked" "$s" "$ATTACK"
  check "$s: a WAF-blocked response keeps its status and hides the server" bash -c \
    "out=\"\$(curl -ks --max-time 3 -D - -o /dev/null --resolve '$s.test:$PORT:127.0.0.1' 'https://$s.test:$PORT$ATTACK')\"; grep -q ' 403' <<<\"\$out\" && ! grep -qi '^server:' <<<\"\$out\""
done
headers "ui-paths unlisted-path" ui-paths /other
headers "ui-redir-ws IP-blocked" ui-redir-ws /app
headers "git-limit rate-limited" git-limit /app

# The role writes the file `caddy fmt` leaves on disk, so the next run and check mode report no change.
cat >"$WORK/caddyfile.yml.play" <<PB
- hosts: localhost
  gather_facts: false
  vars_files:
    - $ROOT/inventory/group_vars/all/cloudflare.yml
    - $ROOT/inventory/group_vars/all/main.yml
    - $ROOT/inventory/group_vars/all/images.yml
    - $ROLE/defaults/main.yml
  tasks:
    - ansible.builtin.include_role: {name: L4_networking/caddy, tasks_from: caddyfile}
PB
fmt() { timeout 60 docker run --rm --network none --user "$(id -u):$(id -g)" -v "$WORK/ingress/Caddyfile:/etc/caddy/Caddyfile" --entrypoint caddy "$IMAGE" fmt "$@" /etc/caddy/Caddyfile >/dev/null 2>&1; }
again() { pb "$WORK/caddyfile.yml.play" -e "@$WORK/catalog.json" -e "caddy_image=$IMAGE" -e waf_mode_default=enforcement -e tailscale_subnet=100.64.0.0/10 -e caddy_type=muscle -e caddy_node_id=muscle-1 -e caddy_acme_email=user@example.com -e "_caddy_effective_uid=$(id -u)" -e "_caddy_effective_gid=$(id -g)" "$@"; }
out="$(again)" || { echo "$out" | tail -20; echo "FAIL: first Caddyfile render"; fail=1; }
fmt --overwrite # the role's fmt step, which follows the first render
check "the rendered Caddyfile is already formatted" fmt --diff
out="$(again --check)"; check "check mode reports no Caddyfile change" grep -q 'changed=0 ' <<<"$out"
out="$(again)"; check "a second run reports no Caddyfile change" grep -q 'changed=0 ' <<<"$out"

# The versioned no-audit paths apply to the UI's overlay too: the token never reaches a log.
code ui-plain '/v1/confirm/SECRETTOKEN123?q=%3Cscript%3Ealert(1)%3C/script%3E' >/dev/null
sleep 1
docker exec "$NAME" cat /data/logs/coraza-audit.log >"$WORK/audit" 2>/dev/null
docker logs "$NAME" >"$WORK/runtime" 2>&1
check "ui-plain: other attacks are still audited" grep -q 'ui-plain' "$WORK/audit"
for f in audit runtime; do
  check "ui-plain: a no-audit path stays out of the $f log" bash -c "! grep -q SECRETTOKEN123 '$WORK/$f'"
done

# Settings the UI's overlay cannot carry are refused instead of silently ignored.
cat >"$WORK/preflight.yml" <<PB
- hosts: localhost
  gather_facts: false
  vars_files: [$ROLE/defaults/main.yml]
  vars: {caddy_type: muscle, waf_mode_default: detection_only}
  tasks:
    - ansible.builtin.include_tasks: $ROLE/tasks/preflight_ingress.yml
PB
preflight() { pb "$WORK/preflight.yml" -e "{\"ingress_security_profiles\":{\"waf\":{}},\"ingress_services\":[$(site p waf "$1")]}"; }
for bad in '"waf_mode":"enforcement"' '"waf_extra_directives":["SecRuleRemoveById 1"]'; do
  field="${bad%%:*}"; field="${field//\"/}"
  out="$(preflight "$UI,$bad")"; rc=$?
  check "ui_managed with $field is refused" test "$rc" -ne 0
  check "the refusal names $field" grep -q "p.test.*$field" <<<"$out"
  out="$(preflight "$bad")"; check "$field alone is accepted" test $? -eq 0
done

# Positive control for the spoofing check: from a trusted proxy the header is the client address.
docker rm -f "$NAME" >/dev/null
SUBNET="$(docker network inspect -f '{{(index .IPAM.Config 0).Subnet}}' "$NAME")"
out="$(pb "$WORK/render.yml" -e "@$WORK/catalog.json" -e "{\"caddy_trusted_proxies\":[\"$SUBNET\"]}")" || { echo "FAIL: render (trusted)"; exit 1; }
docker run -d --name "$NAME" --network "$NAME" -p 127.0.0.1:0:443 "${GIT_MOUNTS[@]}" -v "$WORK/Caddyfile:/etc/caddy/Caddyfile:ro" \
  -v "$OVL:/etc/caddy/ui-managed:ro" -v "$WORK/certs:/etc/caddy/certs:ro" "$IMAGE" >/dev/null || { echo "FAIL: caddy"; exit 1; }
PORT="$(docker port "$NAME" 443/tcp | head -1 | sed 's/.*://')"
for _ in $(seq 30); do [ "$(code git-ws /app)" = 200 ] && break; sleep 1; done
for n in 1 2 3; do got="$(code git-limit /app -H "CF-Connecting-IP: 198.51.100.$n")"; done
check "git-limit: behind a trusted proxy each client has its own bucket" is 200 "$got"
check "ui-xff: from a trusted proxy the forwarded client address counts" is 200 "$(code ui-xff /app -H 'CF-Connecting-IP: 192.0.2.7')"

# Default headers (X-Forwarded-For) behind a proxy that appends to what the client sent: only the
# address the trusted proxy saw may count, never one the client wrote in front of it.
docker rm -f "$NAME" >/dev/null
out="$(pb "$WORK/render.yml" -e "@$WORK/catalog.json" -e "{\"caddy_trusted_proxies\":[\"$SUBNET\"],\"caddy_client_ip_headers\":[]}")" || { echo "FAIL: render (appending proxy)"; exit 1; }
docker run -d --name "$NAME" --network "$NAME" -p 127.0.0.1:0:443 "${GIT_MOUNTS[@]}" -v "$WORK/Caddyfile:/etc/caddy/Caddyfile:ro" \
  -v "$OVL:/etc/caddy/ui-managed:ro" -v "$WORK/certs:/etc/caddy/certs:ro" "$IMAGE" >/dev/null || { echo "FAIL: caddy"; exit 1; }
PORT="$(docker port "$NAME" 443/tcp | head -1 | sed 's/.*://')"
for _ in $(seq 30); do [ "$(code git-ws /app)" = 200 ] && break; sleep 1; done
check "ui-xff: the address the proxy appended counts" is 200 "$(code ui-xff /app -H 'X-Forwarded-For: 192.0.2.7')"
check "ui-xff: an address the client put in front of it is ignored" is 000 \
  "$(code ui-xff /app -H 'X-Forwarded-For: 192.0.2.7, 203.0.113.9')"

[ "$fail" -eq 0 ] && echo "ui-managed: ok"
exit "$fail"
