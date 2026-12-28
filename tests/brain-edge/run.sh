#!/usr/bin/env bash
# Self-test for the "brain is tailnet-only" standard: the edge (Caddy) is refused on a brain, a managed
# playbook removes an existing one, brain is not part of the ingress group in the template, Grafana is
# published on loopback only and exposed through Tailscale Serve, and no dead firewall variable is left.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
fail=0
check() { local d="$1"; shift; if "$@"; then echo "ok: $d"; else echo "FAIL: $d"; fail=1; fi; }
ansible() { (cd "$ROOT" && ANSIBLE_CONFIG="$ROOT/ansible.cfg" "$ROOT/tools/bin/uv" run --locked ansible-playbook "$@"); }

cat >"$WORK/inv.ini" <<'INV'
[brain]
brain-x ansible_connection=local ansible_python_interpreter=/usr/bin/python3
[muscle]
muscle-x ansible_connection=local ansible_python_interpreter=/usr/bin/python3
INV

# 1. The edge playbook refuses a brain with a clear message.
out="$(ansible -i "$WORK/inv.ini" playbooks/l4/edge.yml --limit brain-x -e reverse_proxy_backend=caddy -e target_group=brain 2>&1)"
check "edge refuses a brain" test $? -ne 0
check "edge refusal names the reason" grep -q 'never installed on a brain' <<<"$out"

# 2. The managed removal refuses anything that is not a brain and is a no-op on a clean brain.
out="$(ansible -i "$WORK/inv.ini" playbooks/l4/edge-remove.yml --limit muscle-x -e app_base_dir="$WORK/srv" 2>&1)"
check "removal refuses a muscle" test $? -ne 0
out="$(ansible -i "$WORK/inv.ini" playbooks/l4/edge-remove.yml --limit brain-x -e app_base_dir="$WORK/srv" -e edge_remove_cert_dir="$WORK/certs" -e ansible_become=false 2>&1)"
check "removal on a clean brain succeeds" test $? -eq 0
check "removal on a clean brain changes nothing" grep -q 'changed=0' <<<"$out"

# 2b. A check-mode run never changes anything: a recording stand-in for docker sees only read-only calls.
mkdir -p "$WORK/srv2/ingress" "$WORK/bin"
: >"$WORK/srv2/ingress/docker-compose.yml"
printf '#!/bin/sh\necho "$*" >>"%s/docker.log"\n' "$WORK" >"$WORK/bin/docker"
chmod +x "$WORK/bin/docker"
: >"$WORK/docker.log"
PATH="$WORK/bin:$PATH" ansible -i "$WORK/inv.ini" playbooks/l4/edge-remove.yml --limit brain-x --check -e app_base_dir="$WORK/srv2" -e edge_remove_cert_dir="$WORK/certs2" -e ansible_become=false >/dev/null 2>&1
check "check mode keeps the edge compose file" test -f "$WORK/srv2/ingress/docker-compose.yml"
check "check mode only reads from docker" bash -c "! grep -Eq '^(rm|compose|image rm)' '$WORK/docker.log'"

# 3. Brain is not an ingress host in the template, Makefile default edge target is a muscle.
check "template ingress group has no brain" bash -c "! awk '/^\[ingress:children\]/{f=1;next} /^\[/{f=0} f' '$ROOT/config-template/inventory/hosts.ini.example' | grep -qx brain"
check "deploy-edge defaults to muscle" bash -c "grep -A1 '^deploy-edge:' '$ROOT/Makefile' | grep -q 'EDGE_TARGET=\"\$(if \$(TARGET),\$(TARGET),muscle)\"'"

# 4. Grafana: loopback publish + Tailscale Serve on a brain.
check "grafana published on loopback only" bash -c "grep -qE '127\.0\.0\.1:.*3000' '$ROOT/roles/L3_observability/general/templates/observability-stack-docker-compose.yml.j2' && ! grep -qE '^ +- \"?(0\.0\.0\.0:)?3000:3000' '$ROOT/roles/L3_observability/general/templates/observability-stack-docker-compose.yml.j2'"
check "brain serves Grafana through Tailscale Serve" bash -c "grep -q '^tailscale_serve_enabled: true' '$ROOT/inventory/group_vars/brain/main.yml'"
check "brain stack network is managed by L3 (no Caddy to create it)" bash -c "grep -q '^observability_stack_network_external: false' '$ROOT/inventory/group_vars/brain/main.yml'"

# 5. No dead firewall variables in the group vars.
check "no dead firewall_* variables" bash -c "! grep -rqE '^firewall_(allow|ssh|docker)' '$ROOT/inventory/group_vars/'"
# 6. A brain runs no Caddy, so Alloy and its Caddy log mount are not part of its stack; a host that ships Caddy logs keeps them.
render_stack() { (cd "$ROOT" && tools/bin/uv run --locked python - "$1" <<'PY'
import sys, jinja2
env = jinja2.Environment(undefined=jinja2.ChainableUndefined); env.filters["bool"] = bool; env.filters["hash"] = lambda v, algo: algo
for f in ("observability-stack-docker-compose.yml.j2", "victoriametrics-scrape.yml.j2"):
    t = env.from_string(open("roles/L3_observability/general/templates/" + f).read())
    print(t.render(observability_ship_caddy_logs=(sys.argv[1] == "yes"), observability_file_sha={}))
PY
); }
shipping_off="$(render_stack no)"
shipping_on="$(render_stack yes)"
check "the stack renders" grep -q "grafana" <<<"$shipping_off"
check "brain turns Caddy log shipping off" grep -q '^observability_ship_caddy_logs: false' "$ROOT/inventory/group_vars/brain/main.yml"
check "no Alloy or Caddy mount when shipping is off" bash -c "! grep -Eq 'alloy|caddy-data' <<<\"\$1\"" _ "$shipping_off"
check "Alloy and the Caddy mount stay when shipping is on" grep -q 'caddy-data' <<<"$shipping_on"
exit "$fail"
