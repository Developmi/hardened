#!/usr/bin/env bash
# Optional CrowdSec bouncer on the edge, against a real local API. The parts that need the Caddy module run
# with CADDY_CROWDSEC_IMAGE, or with the pinned image once it carries the module.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
ROLE="$ROOT/roles/L4_networking/caddy"
REF="$(awk -F'"' '/^caddy_image:/ {print $2}' "$ROOT/inventory/group_vars/all/images.yml" | sed 's/:v.*//')"
DIGEST="$(awk -F'"' '/^caddy_image_digest:/ {print $2}' "$ROOT/inventory/group_vars/all/images.yml")"
PINNED="$REF@$DIGEST"
IMAGE="${CADDY_CROWDSEC_IMAGE:-$PINNED}"
LAPI_IMAGE="crowdsecurity/crowdsec:v1.8.3"
NAME="crowdsec-bouncer-test-$$"
KEY="$(openssl rand -hex 24)"
WORK="$(mktemp -d)"
fail=0
# shellcheck disable=SC2329 # run by the EXIT trap
cleanup() {
  docker rm -f -v "$NAME" "$NAME-app" "$NAME-lapi" "$NAME-cut" >/dev/null 2>&1
  docker network rm "$NAME" >/dev/null 2>&1
  rm -rf "$WORK"
}
trap cleanup EXIT
check() { local d="$1"; shift; if "$@"; then echo "ok: $d"; else echo "FAIL: $d"; fail=1; fi; }
# shellcheck disable=SC2329 # run through check
is() { local want="$1" got="$2"; [ "$got" = "$want" ] || { echo "  want $want, got $got"; return 1; }; }
pb() { (cd "$ROOT" && ANSIBLE_CONFIG="$ROOT/ansible.cfg" timeout 300 "$ROOT/tools/bin/uv" run --locked ansible-playbook -i "$WORK/inv.ini" "$@" -e ansible_become=false 2>&1); }
printf '[muscle]\nlocalhost ansible_connection=local ansible_python_interpreter=/usr/bin/python3\n' >"$WORK/inv.ini"

docker network create "$NAME" >/dev/null || { echo "FAIL: network"; exit 1; }
SUBNET="$(docker network inspect -f '{{(index .IPAM.Config 0).Subnet}}' "$NAME")"

site() { printf '{"name":"%s","client":"c","domain":"%s.test","upstream":"app:8080","security_profile":"waf","target_group":"muscle"%s}' "$1" "$1" "${2:+,$2}"; }
catalog() { # catalog <enabled>
  printf '{"caddy_acme_email":"ops@example.com","caddy_crowdsec_enabled":%s,"caddy_crowdsec_trusted_cidrs":["198.51.100.7/32"],' "$1"
  printf '"app_base_dir":"%s","caddy_client_ip_headers":["CF-Connecting-IP"],"caddy_trusted_proxies":["%s"],' "$WORK" "$SUBNET"
  printf '"waf_mode_default":"enforcement","ingress_security_profiles":{"waf":{"import_waf":true}},"ingress_services":['
  site plain; printf ,; site live '"proxy_headers":{"websocket":true}'; printf ']}'
}
cat >"$WORK/render.yml" <<PB
- hosts: all
  gather_facts: false
  vars_files:
    - $ROOT/inventory/group_vars/all/main.yml
    - $ROOT/inventory/group_vars/all/images.yml
    - $ROOT/inventory/group_vars/all/tailscale.yml
    - $ROLE/defaults/main.yml
  tasks:
    - ansible.builtin.template: {src: $ROLE/templates/Caddyfile.j2, dest: "$WORK/Caddyfile", mode: "0644"}
PB
render() { catalog "$1" >"$WORK/catalog.json"; pb "$WORK/render.yml" -e "@$WORK/catalog.json" >"$WORK/render.log" || { tail -20 "$WORK/render.log"; echo "FAIL: render"; exit 1; }; }

# ── A first enable that cannot work is refused before anything is written ──
check "the key and the local API are checked before the edge is touched" bash -c \
  "awk '/file: crowdsec_preflight.yml/{seen=1} /include_tasks: certs.yml/{exit !seen}' '$ROLE/tasks/main.yml'"
printf '%s\n' '- hosts: all' '  gather_facts: false' '  tasks:' "    - ansible.builtin.include_tasks: $ROLE/tasks/crowdsec_preflight.yml" >"$WORK/preflight.yml"
out="$(pb "$WORK/preflight.yml" -e caddy_crowdsec_api_key=short -e crowdsec_lapi_port=1)"
check "a short key is refused" grep -q 'missing or too short' <<<"$out"
out="$(pb "$WORK/preflight.yml" -e "caddy_crowdsec_api_key=$KEY" -e crowdsec_lapi_port=1)"
check "a host without a local API is refused" grep -q 'No CrowdSec local API' <<<"$out"
check "the firewall also opens the relay to a custom Docker address pool" grep -q \
  'ip saddr {{ docker_address_pool_base }} tcp dport {{ caddy_crowdsec_relay_port }} accept' \
  "$ROOT/roles/L2_compliance/general/tasks/security/nftables_rules.yml"

# ── Teardown ──
check "nuke removes what the bouncer installs" grep -q 'tasks_from: crowdsec_remove.yml' "$ROOT/playbooks/ops/nuke.yml"

# The teardown task as nuke.yml writes it, with its `app_root`; check mode, so nothing is removed.
"$ROOT/tools/bin/uv" run --locked --project "$ROOT" python -I - "$ROOT/playbooks/ops/nuke.yml" "$WORK/nuke.yml" <<'PY'
import json, sys, yaml
play = next(p for p in yaml.safe_load(open(sys.argv[1])) if "tasks" in p)
task = next(t for t in play["tasks"] if t.get("ansible.builtin.include_role", {}).get("tasks_from") == "crowdsec_remove.yml")
json.dump([{"hosts": "all", "gather_facts": False, "vars": {"app_root": play["vars"]["app_root"]}, "tasks": [task]}], open(sys.argv[2], "w"))
PY
out="$(pb "$WORK/nuke.yml" --check)"
check "the nuke teardown of the bouncer runs" test $? -eq 0

# ── Off by default ──
render false
check "off: the Caddyfile never mentions crowdsec" test "$(grep -ciE '^ *(order )?crowdsec|crowdsec_untrusted' "$WORK/Caddyfile")" = 0

# ── An image without the module is refused before anything is written ──
cat >"$WORK/image.yml" <<PB
- hosts: all
  gather_facts: false
  tasks:
    - ansible.builtin.include_tasks: $ROLE/tasks/crowdsec_image.yml
PB
image_check() { pb "$WORK/image.yml" -e "caddy_image=$1"; }
if ! docker run --rm --network none --entrypoint caddy "$PINNED" list-modules 2>/dev/null | grep -qx crowdsec; then
  out="$(image_check "$PINNED")"
  check "an image without the module is refused" test $? -ne 0
  check "the refusal says what is missing" grep -q 'has no crowdsec module' <<<"$out"
fi

if ! docker run --rm --network none --entrypoint caddy "$IMAGE" list-modules 2>/dev/null | grep -qx crowdsec; then
  echo "SKIP: no image with the crowdsec module (set CADDY_CROWDSEC_IMAGE); bouncer behaviour not tested"
  [ "$fail" -eq 0 ] && echo "crowdsec-bouncer: ok"
  exit "$fail"
fi
out="$(image_check "$IMAGE")"; check "an image with the module is accepted" test $? -eq 0

# ── Bouncer behaviour ──
render true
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
else
  printf 'HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok'
fi
SH
chmod 755 "$WORK" "$WORK/app.sh" "$WORK/certs" "$WORK/certs/c"; chmod 644 "$WORK"/certs/c/*.pem
docker run -d --name "$NAME-app" --network "$NAME" --network-alias app -v "$WORK/app.sh:/app.sh:ro" \
  --entrypoint nc "$IMAGE" -lk -p 8080 -e /app.sh >/dev/null || { echo "FAIL: backend"; exit 1; }
docker run -d --name "$NAME-lapi" --network "$NAME" --network-alias lapi -p 127.0.0.1:0:8080 \
  -e DISABLE_ONLINE_API=true -e NO_HUB_UPGRADE=true -e CROWDSEC_BYPASS_DB_VOLUME_CHECK=true -e "BOUNCER_KEY_edge=$KEY" "$LAPI_IMAGE" >/dev/null || { echo "FAIL: lapi"; exit 1; }
for _ in $(seq 60); do docker exec "$NAME-lapi" cscli lapi status >/dev/null 2>&1 && break; sleep 1; done
for ip in 203.0.113.9 100.64.0.5 198.51.100.7; do
  docker exec "$NAME-lapi" cscli decisions add --ip "$ip" --duration 1h >/dev/null 2>&1 || { echo "FAIL: ban $ip"; exit 1; }
done

caddy_up() {
  docker rm -f "$NAME" >/dev/null 2>&1
  docker run -d --name "$NAME" --network "$NAME" -p 127.0.0.1:0:443 -e CROWDSEC_LAPI_URL=http://lapi:8080 \
    -v "$WORK/key:/etc/caddy/crowdsec-bouncer.key:ro" -v "$WORK/Caddyfile:/etc/caddy/Caddyfile:ro" -v "$WORK/certs:/etc/caddy/certs:ro" \
    "$IMAGE" >/dev/null || { echo "FAIL: caddy"; exit 1; }
  PORT="$(docker port "$NAME" 443/tcp | head -1 | sed 's/.*://')"
  for _ in $(seq 30); do [ "$(code plain 192.0.2.1)" = 200 ] && return 0; sleep 1; done
  docker logs "$NAME" 2>&1 | grep -iE "error|crowdsec" | tail -8 | cut -c1-300; echo "FAIL: caddy did not start"; exit 1
}
code() { # code <site> <client ip> [curl args]
  local h="$1.test" ip="$2"; shift 2
  curl -ks --http1.1 --max-time 3 -o /dev/null -w '%{http_code}' --resolve "$h:$PORT:127.0.0.1" \
    -A 'Mozilla/5.0' -H 'Accept: */*' -H "CF-Connecting-IP: $ip" "$@" "https://$h:$PORT/app"
}
ws() { code live "$1" -H 'Connection: Upgrade' -H 'Upgrade: websocket' -H 'Sec-WebSocket-Version: 13' -H "Sec-WebSocket-Key: $(openssl rand -base64 16)"; }
# The list is pulled in the background: wait for it before judging.
# shellcheck disable=SC2329 # run through check
banned() { for _ in $(seq 20); do [ "$(code plain 203.0.113.9)" = 403 ] && return 0; sleep 1; done; return 1; }

printf %s "$KEY" >"$WORK/key"; chmod 644 "$WORK/key"
caddy_up
check "a banned address is refused" banned
check "a banned address is refused on a websocket upgrade" is 403 "$(ws 203.0.113.9)"
check "another address upgrades" is 101 "$(ws 192.0.2.1)"
check "the tailnet is never refused" is 200 "$(code plain 100.64.0.5)"
check "an address the operator trusts is never refused" is 200 "$(code plain 198.51.100.7)"
hdrs="$(curl -ks --max-time 3 -D - -o /dev/null --resolve "plain.test:$PORT:127.0.0.1" -H 'CF-Connecting-IP: 203.0.113.9' "https://plain.test:$PORT/app")"
check "a refused request carries the security headers" grep -qi '^strict-transport-security:' <<<"$hdrs"

# ── The host check that alerts ──
URL="http://$(docker port "$NAME-lapi" 8080/tcp | head -1)"
printf 'X-Api-Key: %s\n' "$KEY" >"$WORK/header"; printf 'X-Api-Key: wrong\n' >"$WORK/bad-header"
probe() { timeout 30 bash "$ROLE/files/caddy-crowdsec-check.sh" "$URL" "$@" >/dev/null 2>&1; }
check "the check passes while the local API answers" probe "$WORK/header"
check "the check fails when the key is refused" is 1 "$(probe "$WORK/bad-header"; echo $?)"
check "the check passes from a connected edge container" probe "$WORK/header" "$NAME"
# The host firewall can close the way from the container while the host itself still reaches the API.
docker run -d --name "$NAME-cut" --network none -e CROWDSEC_LAPI_URL=http://lapi:8080 --entrypoint sleep "$IMAGE" 60 >/dev/null
check "the check fails when the edge container cannot reach the API" is 1 "$(probe "$WORK/header" "$NAME-cut"; echo $?)"
check "the check does not require an edge container" probe "$WORK/header" "$NAME-absent"

docker stop "$NAME-lapi" >/dev/null
check "the check fails while the local API is down" is 1 "$(probe "$WORK/header"; echo $?)"
sleep 2
check "while the API is down the last ban list stays" is 403 "$(code plain 203.0.113.9)"
caddy_up
check "restarted with the API down, traffic passes" is 200 "$(code plain 203.0.113.9)"

[ "$fail" -eq 0 ] && echo "crowdsec-bouncer: ok"
exit "$fail"
