#!/usr/bin/env bash
# With the UI enabled the admin API can replace the whole edge config, so only the control network may reach
# it. Runs the pinned image on the rendered Caddyfile with the two networks and aliases of the rendered compose.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
ROLE="$ROOT/roles/L4_networking/caddy"
REF="$(awk -F'"' '/^caddy_image:/ {print $2}' "$ROOT/inventory/group_vars/all/images.yml" | sed 's/:v.*//')"
DIGEST="$(awk -F'"' '/^caddy_image_digest:/ {print $2}' "$ROOT/inventory/group_vars/all/images.yml")"
IMAGE="$REF@$DIGEST"
NAME="admin-api-test-$$"
WORK="$(mktemp -d)"
fail=0
# shellcheck disable=SC2329 # run by the EXIT trap
cleanup() {
  docker rm -f "$NAME" >/dev/null 2>&1
  docker network rm "$NAME-public" "$NAME-control" >/dev/null 2>&1
  rm -rf "$WORK"
}
trap cleanup EXIT
check() { local d="$1"; shift; if "$@"; then echo "ok: $d"; else echo "FAIL: $d"; fail=1; fi; }
pb() { (cd "$ROOT" && ANSIBLE_CONFIG="$ROOT/ansible.cfg" timeout 300 "$ROOT/tools/bin/uv" run --locked ansible-playbook -i "$WORK/inv.ini" "$@" -e ansible_become=false 2>&1); }
printf '[muscle]\nlocalhost ansible_connection=local ansible_python_interpreter=/usr/bin/python3\n' >"$WORK/inv.ini"

cat >"$WORK/render.yml" <<PB
- hosts: all
  gather_facts: false
  vars_files:
    - $ROOT/inventory/group_vars/all/main.yml
    - $ROOT/inventory/group_vars/all/images.yml
    - $ROOT/inventory/group_vars/all/tailscale.yml
    - $ROLE/defaults/main.yml
  vars:
    _caddy_effective_uid: 1337
    _caddy_effective_gid: 1337
  tasks:
    - ansible.builtin.template: {src: $ROLE/templates/Caddyfile.j2, dest: "$WORK/Caddyfile", mode: "0644"}
    - ansible.builtin.template: {src: $ROLE/templates/docker-compose.yml.j2, dest: "$WORK/compose.yml", mode: "0644"}
PB
out="$(pb "$WORK/render.yml" -e '{"caddy_admin_enabled":true,"caddy_ui_enabled":true,"caddy_acme_email":"ops@example.com","caddy_trusted_proxies":["192.0.2.0/24"],"ingress_services":[],"app_base_dir":"/srv/app"}')" ||
  { echo "$out" | tail -20; echo "FAIL: render"; exit 1; }

# Aliases the compose file gives the caddy service on each network.
aliases() { # aliases <network>
  (cd "$ROOT" && tools/bin/uv run --locked python -I -c 'import sys,yaml
nets = yaml.safe_load(open(sys.argv[1]))["services"]["caddy"]["networks"]
print(" ".join((nets.get(sys.argv[2]) or {}).get("aliases", []) if isinstance(nets, dict) else []))' "$WORK/compose.yml" "$1")
}
read -ra CONTROL <<<"$(aliases caddy-admin-net)"

chmod 755 "$WORK"
for net in "$NAME-public" "$NAME-control"; do
  docker network create "$net" >/dev/null || { echo "FAIL: network"; exit 1; }
done
docker create --name "$NAME" --network "$NAME-public" --network-alias caddy-waf -v "$WORK/Caddyfile:/etc/caddy/Caddyfile:ro" "$IMAGE" >/dev/null || { echo "FAIL: create"; exit 1; }
ALIAS_ARGS=(--alias caddy-waf); for a in "${CONTROL[@]}"; do ALIAS_ARGS+=(--alias "$a"); done
docker network connect "${ALIAS_ARGS[@]}" "$NAME-control" "$NAME" || { echo "FAIL: connect"; exit 1; }
docker start "$NAME" >/dev/null || { echo "FAIL: start"; exit 1; }

from() { # from <network> <url> [curl args] -> HTTP status, 000 when nothing listens there
  local net="$1" url="$2"; shift 2
  docker run --rm --network "$net" --entrypoint curl "$IMAGE" -s -o /dev/null -w '%{http_code}' --max-time 3 "$@" "$url"
}
# shellcheck disable=SC2329 # run through check
is() { local want="$1" got="$2"; [ "$got" = "$want" ] || { echo "  want $want, got $got"; return 1; }; }
for _ in $(seq 30); do [ "$(from "$NAME-control" http://caddy-waf:2019/config/)" = 200 ] && break; sleep 1; done

check "the UI reaches the admin API on the control network" is 200 "$(from "$NAME-control" http://caddy-waf:2019/config/)"
check "an app on the public network cannot reach the admin API" is 000 "$(from "$NAME-public" http://caddy-waf:2019/config/)"
check "metrics stay scrapeable on the public network" is 200 "$(from "$NAME-public" http://caddy-waf:2021/metrics)"
check "the metrics port serves nothing else" is 404 "$(from "$NAME-public" http://caddy-waf:2021/config/)"
check "the role's reload still works" docker exec "$NAME" caddy reload --config /etc/caddy/Caddyfile
reload() { docker exec "$NAME" sh -c "$(cat "$ROOT/roles/L4_networking/caddy/files/caddy-reload.sh")" 2>/dev/null; }
check "a reload of the same config is reported unchanged" grep -qx unchanged <<<"$(reload)"
printf '\n:9999 {\n\trespond 204\n}\n' >>"$WORK/Caddyfile"
check "a reload of a changed config is not reported unchanged" test -z "$(reload)"
URL=http://caddy-control:2019/config/
check "the verify playbook probes the control address" grep -q "'$URL'" "$ROOT/playbooks/l4/verify-caddy.yml"
check "the control address answers inside the container" docker exec "$NAME" curl -fsS -o /dev/null --max-time 3 "$URL"
[ "$fail" -eq 0 ] || docker logs "$NAME" 2>&1 | grep '"error"' | tail -5 | cut -c1-300

[ "$fail" -eq 0 ] && echo "admin-api: ok"
exit "$fail"
