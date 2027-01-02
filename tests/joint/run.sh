#!/usr/bin/env bash
# Joint test of the edge: the files the role renders, its compose file, the caddy-waf image and caddy-waf-ui.
# CADDY_IMAGE and CADDY_UI_IMAGE default to the pinned images; CrowdSec is tested when the edge image has
# the module. Demo sites only, every container and network is removed on exit (KEEP=1 leaves them running).
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
ROLE="$ROOT/roles/L4_networking/caddy"
# pinned <name>: the image group_vars pins, by digest.
pinned() {
  awk -F'"' -v n="$1" '$0 ~ "^"n":" {ref=$2; sub(/:v.*/, "", ref)} $0 ~ "^"n"_digest:" {print ref"@"$2}' "$ROOT/inventory/group_vars/all/images.yml"
}
IMAGE="${CADDY_IMAGE:-$(pinned caddy_image)}"
UI_IMAGE="${CADDY_UI_IMAGE:-$(pinned caddy_ui_image)}"
LAPI_IMAGE="crowdsecurity/crowdsec:v1.8.3"
NAME="joint-$$"
WORK="$(mktemp -d)"
TOKEN="$(openssl rand -hex 32)"
KEY="$(openssl rand -hex 24)"
fail=0
CROWDSEC=false
docker run --rm --network none --entrypoint caddy "$IMAGE" list-modules 2>/dev/null | grep -qx crowdsec && CROWDSEC=true

compose() { docker compose -p "$NAME" -f "$WORK/ingress/docker-compose.yml" -f "$WORK/override.yml" "$@"; }
# shellcheck disable=SC2329 # run by the EXIT trap
cleanup() {
  [ -n "${KEEP:-}" ] && { echo "kept: $NAME $WORK"; return; }
  compose down -v --timeout 5 >/dev/null 2>&1
  docker rm -f -v "$NAME-app" "$NAME-lapi" >/dev/null 2>&1
  docker network rm "$NAME-public" "$NAME-admin" >/dev/null 2>&1
  rm -rf "$WORK"
}
trap cleanup EXIT
check() { local d="$1"; shift; if "$@"; then echo "ok: $d"; else echo "FAIL: $d"; fail=1; fi; }
# shellcheck disable=SC2329 # run through check
is() { local want="$1" got="$2"; [ "$got" = "$want" ] || { echo "  want $want, got $got"; return 1; }; }
pb() { (cd "$ROOT" && ANSIBLE_CONFIG="$ROOT/ansible.cfg" timeout 300 "$ROOT/tools/bin/uv" run --locked ansible-playbook -i "$WORK/inv.ini" "$@" -e ansible_become=false 2>&1); }
printf '[muscle]\nlocalhost ansible_connection=local ansible_python_interpreter=/usr/bin/python3\n' >"$WORK/inv.ini"

# ── Catalog of demo sites ──────────────────────────────────────────────
site() { # site <name> <extra json>
  printf '{"name":"%s","client":"demo","domain":"%s.test","upstream":"app:8080","security_profile":"waf","target_group":"muscle"%s}' "$1" "$1" "${2:+,$2}"
}
{
  printf '{"app_base_dir":"%s","caddy_image":"%s","caddy_ui_image":"%s",' "$WORK" "$IMAGE" "$UI_IMAGE"
  printf '"shared_network_name":"%s-public","caddy_admin_network_name":"%s-admin",' "$NAME" "$NAME"
  printf '"caddy_admin_enabled":true,"caddy_ui_enabled":true,"caddy_ui_token":"%s","caddy_ghcr_login":false,' "$TOKEN"
  printf '"caddy_user_uid":%s,"caddy_user_gid":%s,"caddy_acme_email":"ops@example.com",' "$(id -u)" "$(id -g)"
  printf '"caddy_crowdsec_enabled":%s,"caddy_client_ip_headers":["CF-Connecting-IP"],"waf_mode_default":"detection_only",' "$CROWDSEC"
  printf '"caddy_crowdsec_api_key":"%s","caddy_crowdsec_lapi_url":"http://lapi:8080",' "$KEY"
  printf '"caddy_trusted_proxies":["172.16.0.0/12","192.168.0.0/16","10.0.0.0/8"],'
  printf '"ingress_security_profiles":{"waf":{"import_waf":true}},"ingress_services":['
  site chat '"ui_managed":true,"proxy_headers":{"websocket":true}'; printf ,
  site shop '"ui_managed":true,"waf_no_audit_paths":["/confirm"]'; printf ,
  site docs ''
  printf ']}'
} >"$WORK/catalog.json"

cat >"$WORK/render.yml" <<PB
- hosts: all
  gather_facts: true
  vars_files:
    - $ROOT/inventory/group_vars/all/main.yml
    - $ROOT/inventory/group_vars/all/images.yml
    - $ROOT/inventory/group_vars/all/tailscale.yml
    - $ROLE/defaults/main.yml
  vars:
    _caddy_effective_uid: "$(id -u)"
    _caddy_effective_gid: "$(id -g)"
  tasks:
    - ansible.builtin.file: {path: "$WORK/ingress/ui-managed", state: directory, mode: "0755"}
    - ansible.builtin.include_role: {name: $ROLE, tasks_from: caddyfile.yml}
    - ansible.builtin.include_role: {name: $ROLE, tasks_from: ui_managed.yml}
    - ansible.builtin.include_role: {name: $ROLE, tasks_from: crowdsec_key.yml}
      when: caddy_crowdsec_enabled
    # As in the role: a new Caddyfile recreates both containers, so neither keeps reading the old file.
    - ansible.builtin.stat: {path: "$WORK/ingress/Caddyfile"}
      register: _cf
    - ansible.builtin.set_fact: {caddyfile_sha256: "{{ _cf.stat.checksum }}"}
    - ansible.builtin.template: {src: $ROLE/templates/docker-compose.yml.j2, dest: "$WORK/ingress/docker-compose.yml", mode: "0644"}
    - ansible.builtin.template: {src: $ROLE/templates/caddy-ui.env.j2, dest: "$WORK/ingress/.caddy-ui.env", mode: "0600"}
PB
render() { pb "$WORK/render.yml" -e "@$WORK/catalog.json"; }
mkdir -p "$WORK/ingress/caddy-data/logs" "$WORK/ingress/caddy-config" "$WORK/ingress/backups" "$WORK/certs/demo"
# The role creates the logs with this mode; the UI must read them as the same user.
touch "$WORK/ingress/caddy-data/logs/coraza-audit.log"; chmod 640 "$WORK/ingress/caddy-data/logs/coraza-audit.log"
out="$(render)" || { echo "$out" | tail -30; echo "FAIL: render"; exit 1; }
out="$(render)" || { echo "$out" | tail -30; echo "FAIL: second render"; exit 1; }
check "a second render changes nothing" grep -q ' changed=0 ' <<<"$out"

openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=test -keyout "$WORK/certs/demo/privkey.pem" \
  -out "$WORK/certs/demo/fullchain.pem" >/dev/null 2>&1 || { echo "FAIL: openssl"; exit 1; }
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
else
  printf 'HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok'
fi
SH
chmod 755 "$WORK" "$WORK/app.sh"

# The only differences from a host: container names, ports on loopback and the certificate folder.
cat >"$WORK/override.yml" <<YML
services:
  caddy:
    container_name: $NAME-caddy
    ports: !override ["127.0.0.1:0:443"]
    volumes: ["$WORK/certs:/etc/caddy/certs:ro"]
    networks:
      $NAME-public: {aliases: [caddy-waf]}
      $NAME-admin: {aliases: [caddy-waf]}
  caddy-waf-ui:
    container_name: $NAME-ui
    ports: !override ["127.0.0.1:0:8080"]
YML

for net in "$NAME-public" "$NAME-admin"; do
  docker network create "$net" >/dev/null || { echo "FAIL: network"; exit 1; }
done
docker run -d --name "$NAME-app" --network "$NAME-public" --network-alias app -v "$WORK/app.sh:/app.sh:ro" \
  --entrypoint nc "$IMAGE" -lk -p 8080 -e /app.sh >/dev/null || { echo "FAIL: backend"; exit 1; }
if [ "$CROWDSEC" = true ]; then
  docker run -d --name "$NAME-lapi" --network "$NAME-admin" --network-alias lapi -e DISABLE_ONLINE_API=true \
    -e NO_HUB_UPGRADE=true -e CROWDSEC_BYPASS_DB_VOLUME_CHECK=true -e "BOUNCER_KEY_edge=$KEY" "$LAPI_IMAGE" >/dev/null || { echo "FAIL: lapi"; exit 1; }
  for _ in $(seq 60); do docker exec "$NAME-lapi" cscli lapi status >/dev/null 2>&1 && break; sleep 1; done
  docker exec "$NAME-lapi" cscli decisions add --ip 203.0.113.9 --duration 1h >/dev/null 2>&1 || { echo "FAIL: ban"; exit 1; }
fi
compose up -d --wait --wait-timeout 90 >"$WORK/up.log" 2>&1 ||
  { tail -5 "$WORK/up.log"; docker logs "$NAME-caddy" 2>&1 | grep '"error"' | tail -5; docker logs "$NAME-ui" 2>&1 | tail -10; echo "FAIL: compose up"; exit 1; }
echo "ok: caddy and the UI are healthy"
PORT="$(docker port "$NAME-caddy" 443/tcp | head -1 | sed 's/.*://')"
UI="http://$(docker port "$NAME-ui" 8080/tcp | head -1)"
[ -n "${KEEP:-}" ] && echo "port=$PORT ui=$UI token=$TOKEN"

code() { # code <site> <path> [curl args]  -> HTTP status, 000 when the connection is dropped
  local h="$1.test" p="$2"; shift 2
  curl -ks --http1.1 --max-time 3 -o /dev/null -w '%{http_code}' --resolve "$h:$PORT:127.0.0.1" \
    -A 'Mozilla/5.0' -H 'Accept: */*' "$@" "https://$h:$PORT$p"
}
ws() { code "$1" /app -H 'Connection: Upgrade' -H 'Upgrade: websocket' -H 'Sec-WebSocket-Version: 13' -H "Sec-WebSocket-Key: $(openssl rand -base64 16)" "${@:2}"; }
api() { # api <method> <path> [json]
  curl -s --max-time 10 -X "$1" -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' ${3:+-d "$3"} "$UI$2"
}
ATTACK='/app?q=%3Cscript%3Ealert(1)%3C%2Fscript%3E'
from() { docker run --rm --network "$1" --entrypoint curl "$IMAGE" -s -o /dev/null -w '%{http_code}' --max-time 3 "$2"; }

for s in chat shop docs; do check "$s is served" is 200 "$(code "$s" /app)"; done
check "chat upgrades to a websocket" is 101 "$(ws chat)"
check "an app on the data network cannot reach the admin API" is 000 "$(from "$NAME-public" http://caddy-waf:2019/config/)"
check "an app on the data network cannot reach the UI" is 000 "$(from "$NAME-public" http://caddy-waf-ui:8080/health)"
check "the UI requires the token" is 401 "$(curl -s -o /dev/null -w '%{http_code}' "$UI/api/sites")"
if [ "$CROWDSEC" = true ]; then
  # shellcheck disable=SC2329 # run through check
  banned() { for _ in $(seq 20); do [ "$(code docs /app -H 'CF-Connecting-IP: 203.0.113.9')" = 403 ] && return 0; sleep 1; done; return 1; }
  check "a banned client is refused" banned
  check "a banned client is refused on a websocket" is 403 "$(ws chat -H 'CF-Connecting-IP: 203.0.113.9')"
  check "the bouncer key is not in the container's environment" is 0 \
    "$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$NAME-caddy" | grep -c "$KEY")"
fi

# ── What caddy-waf-ui writes takes effect on the running edge ──
check "detection only lets the attack through" is 200 "$(code chat "$ATTACK")"
check "the UI switches a site to blocking" grep -q success <<<"$(api PUT /api/sites/chat.test/mode '{"mode":"On"}')"
sleep 2
check "the attack is then blocked" is 403 "$(code chat "$ATTACK")"
check "the UI blocks an address" grep -q success <<<"$(api PUT /api/sites/chat.test/iprules '{"denylist":["198.51.100.66/32"]}')"
sleep 2
check "the blocked address is refused" is 401 "$(code chat /app -H 'CF-Connecting-IP: 198.51.100.66')"
check "the blocked address is refused on a websocket" is 401 "$(ws chat -H 'CF-Connecting-IP: 198.51.100.66')"
check "another address is served" is 200 "$(code chat /app -H 'CF-Connecting-IP: 198.51.100.1')"
api PUT /api/sites/chat.test/exclusions '{"exclusions":[{"type":"tag","value":"attack-xss"}]}' >/dev/null; sleep 2
check "an exclusion added in the UI takes effect" is 200 "$(code chat "$ATTACK")"
api PUT /api/sites/chat.test/exclusions '{"exclusions":[]}' >/dev/null; sleep 2
check "removing it takes effect too" is 403 "$(code chat "$ATTACK")"
curl -s -c "$WORK/jar" -o /dev/null -d "token=$TOKEN" "$UI/login"
check "the UI reads the detections from the audit log" grep -q 941100 <<<"$(curl -s -b "$WORK/jar" "$UI/logs")"

# ── A second deploy keeps what the UI wrote ──
out="$(render)" || { echo "$out" | tail -30; echo "FAIL: render after UI writes"; exit 1; }
check "a deploy after UI changes rewrites nothing" grep -q ' changed=0 ' <<<"$out"
check "the role's reload accepts the UI's files" docker exec "$NAME-caddy" caddy reload --config /etc/caddy/Caddyfile
check "the site still blocks after the reload" is 403 "$(code chat "$ATTACK")"
[ "$CROWDSEC" = true ] && check "the ban list survives the UI's reloads" banned

# ── Overlays written by caddy-waf-ui before 1.5.0 are pointed out, not touched ──
legacy='abort @deny_legacy_remote_ip\n@deny_legacy_remote_ip {\n    not remote_ip 198.51.100.1/32\n}\n'
printf '%b' "$legacy" >"$WORK/ingress/ui-managed/ip-rules-shop_test.conf"
printf 'SecAuditLogParts ABCDEFGHIJKZ\n' >>"$WORK/ingress/ui-managed/waf-chat_test.conf"
out="$(render)"
check "a deploy names an overlay with an IP rule of an older UI" grep -q 'older caddy-waf-ui.*ip-rules-shop_test.conf' <<<"$out"
check "and one that still logs request bodies" grep -q 'older caddy-waf-ui.*waf-chat_test.conf' <<<"$out"
check "without rewriting it" grep -q 'not remote_ip' "$WORK/ingress/ui-managed/ip-rules-shop_test.conf"

[ "$fail" -eq 0 ] && echo "joint: ok"
exit "$fail"
