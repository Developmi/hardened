#!/usr/bin/env bash
# Self-test for the per-site rate limit options of the edge: exclude_paths skips the limit only for GET/HEAD
# under a static prefix, a POST or a dynamic route stays limited, unsafe patterns are refused, sites that do not
# use the option render exactly as before, the limit key is configurable, and missing hardening is reported.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
fail=0
check() { local d="$1"; shift; if "$@"; then echo "ok: $d"; else echo "FAIL: $d"; fail=1; fi; }
ROLE="$ROOT/roles/L4_networking/caddy"
pb() { (cd "$ROOT" && ANSIBLE_CONFIG="$ROOT/ansible.cfg" timeout 300 "$ROOT/tools/bin/uv" run --locked ansible-playbook -i "$WORK/inv.ini" "$@" -e ansible_become=false 2>&1); }
printf '[muscle]\nlocalhost ansible_connection=local ansible_python_interpreter=/usr/bin/python3\n' >"$WORK/inv.ini"

cat >"$WORK/render.yml" <<PB
- hosts: localhost
  gather_facts: false
  vars_files:
    - $ROOT/inventory/group_vars/all/cloudflare.yml
    - $ROOT/inventory/group_vars/all/main.yml
    - $ROOT/roles/L4_networking/caddy/defaults/main.yml
    - $ROOT/molecule/L4_networking/vars.yml
  tasks:
    - ansible.builtin.template: {src: $ROLE/templates/Caddyfile.j2, dest: "{{ out }}"}
PB
cat >"$WORK/preflight.yml" <<PB
- hosts: localhost
  gather_facts: false
  vars_files:
    - $ROOT/roles/L4_networking/caddy/defaults/main.yml
    - $ROOT/molecule/L4_networking/vars.yml
  tasks:
    - ansible.builtin.include_tasks: $ROLE/tasks/preflight_ingress.yml
PB
render() { pb "$WORK/render.yml" -e "out=$1" "${@:2}" >/dev/null; }
svc() { # svc <extra json for the service's rate_limit>
  cat <<J
{"ingress_services":[{"name":"s","client":"c","domain":"s.example.com","upstream":"127.0.0.1:8080","security_profile":"default","target_group":"muscle","rate_limit":{"zone":"s","events":5,"window":"1m","key":"{client_ip}"$1}}]}
J
}

# 1. No exclude_paths: no match block, key unchanged.
svc '' >"$WORK/a.json"; render "$WORK/a.caddy" -e "@$WORK/a.json"
check "no exclusion renders no match block" bash -c "! grep -q 'match {' '$WORK/a.caddy'"
# 2. With exclude_paths: GET/HEAD static prefixes and exact files skip the limit; everything else stays limited.
svc ',"exclude_paths":["/assets/*","/favicon.ico"]' >"$WORK/b.json"; render "$WORK/b.caddy" -e "@$WORK/b.json"
check "exclusion keeps the limit for every method but GET/HEAD" grep -q "in \['GET','HEAD'\]" "$WORK/b.caddy"
check "prefix becomes startsWith" grep -q "startsWith('/assets/')" "$WORK/b.caddy"
check "exact file becomes equality" grep -q "== '/favicon.ico'" "$WORK/b.caddy"
check "path tricks are never excluded" grep -q '%2e' "$WORK/b.caddy"
# 3. The rendered file is valid for the pinned Caddy when its image is already local (never pulled).
img="$(docker images --no-trunc --format '{{.ID}}' ghcr.io/developmi/caddy-waf 2>/dev/null | head -1)"
if [ -n "$img" ]; then
  mkdir -p "$WORK/v"; cp "$WORK/b.caddy" "$WORK/v/Caddyfile"
  # Only the rate limit site block matters: adapt it alone (snippets and global options need plugins and files).
  awk '/^s.example.com \{/{f=1} f{print}' "$WORK/b.caddy" | sed -e '/import /d' -e '/coraza_waf/,/^    }$/d' >"$WORK/v/Caddyfile" || true
  out="$(timeout 120 docker run --rm --network none -v "$WORK/v:/c:ro" --entrypoint caddy "$img" adapt --config /c/Caddyfile 2>&1)"
  check "rate limit block adapts with the pinned Caddy" bash -c "grep -q '\"handler\":\"rate_limit\"' <<<\"\$1\"" _ "$out"
else echo "skip: pinned Caddy image not present locally"; fi

# 4. Preflight: safe values pass, unsafe values are refused with the field named.
ok() { echo "{\"ingress_services\":[{\"name\":\"s\",\"domain\":\"s.example.com\",\"upstream\":\"u:1\",\"security_profile\":\"default\",\"target_group\":\"muscle\",\"rate_limit\":{\"zone\":\"s\",\"events\":5,\"exclude_paths\":$1}}]}" >"$WORK/p.json"; pb "$WORK/preflight.yml" -e "@$WORK/p.json"; }
out="$(ok '["/assets/*","/_nuxt/*","/favicon.ico"]')"; check "safe paths pass" test $? -eq 0
for bad in '["*.js"]' '["/*"]' '["assets/*"]' '["/a/../b/*"]' '["/assets/*.css"]' '"/assets/*"' '["/a b/*"]' '["/x`y/*"]'; do
  out="$(ok "$bad")"; rc=$?
  check "refuses $bad" test $rc -ne 0
  check "refusal names exclude_paths for $bad" grep -q 'exclude_paths' <<<"$out"
done
# 5. Missing catalog pieces give a clear error.
out="$(pb "$WORK/preflight.yml" -e '{"ingress_services":[{"name":"s","domain":"s.example.com","upstream":"u:1","security_profile":"x","target_group":"muscle"}],"ingress_security_profiles":null}')"
check "missing ingress_security_profiles is explained" grep -q 'ingress_security_profiles' <<<"$out"
out="$(pb "$WORK/preflight.yml" -e '{"caddy_type":"brain"}')"
check "wrong caddy_type is explained" grep -q "caddy_type must be 'muscle'" <<<"$out"
# 6. Warnings for missing hardening do not fail the run.
echo '{"ingress_services":[{"name":"s","domain":"s.example.com","upstream":"u:1","security_profile":"default","target_group":"muscle"}]}' >"$WORK/w.json"
out="$(pb "$WORK/preflight.yml" -e "@$WORK/w.json")"; check "warnings do not fail" test $? -eq 0
check "warns about missing headers" grep -q 'csp, referrer_policy, permissions_policy' <<<"$out"
check "warns about missing tls_client_auth" grep -q 'tls_client_auth' <<<"$out"

# 7. The limit key and the underscore header list are configurable; defaults are unchanged.
echo '{}' >"$WORK/e.json"; render "$WORK/d.caddy" -e "@$WORK/e.json"
check "default snippet key is unchanged" bash -c "awk '/^\(rate_limiting\)/{f=1} f&&/key/{print; exit}' '$WORK/d.caddy' | grep -q '{remote_host}'"
check "no underscore option by default" bash -c "! grep -q expected_underscore_headers '$WORK/d.caddy'"
render "$WORK/k.caddy" -e '{"caddy_rate_limit_key":"{client_ip}","caddy_expected_underscore_headers":["x_api_key"]}'
check "snippet key follows caddy_rate_limit_key" bash -c "awk '/^\(rate_limiting\)/{f=1} f&&/key/{print; exit}' '$WORK/k.caddy' | grep -q '{client_ip}'"
check "underscore headers are rendered" grep -q 'expected_underscore_headers x_api_key' "$WORK/k.caddy"
exit $fail
