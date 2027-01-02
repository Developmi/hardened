#!/usr/bin/env bash
# Self-test for CrowdSec LAPI port alignment:
# - One variable (crowdsec_lapi_port, default 8088) drives config.yaml.local, local_api_credentials.yaml,
#   and crowdsec-firewall-bouncer.yaml.
# - Only the URL changes; login, password, and api_key are untouched and never displayed.
# - Existing file mode is preserved.
# - Order: write all files, restart CrowdSec, wait for LAPI /health, restart bouncer, verify both authenticate.
# - Debian 13 skips the bouncer.
# - bouncer.yml does not register a duplicate bouncer when one already exists under another name.
# - Second run changes nothing (changed=0) and --check --diff succeeds cleanly.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
WORK="$(mktemp -d)"
MOCK_PID=""
# shellcheck disable=SC2329
cleanup() {
  if [ -n "$MOCK_PID" ] && kill -0 "$MOCK_PID" 2>/dev/null; then
    kill "$MOCK_PID" 2>/dev/null || true
    wait "$MOCK_PID" 2>/dev/null || true
  fi
  rm -rf "$WORK"
}
trap cleanup EXIT

fail=0
check() { local d="$1"; shift; if "$@"; then echo "ok: $d"; else echo "FAIL: $d"; fail=1; fi; }

TASKS="$ROOT/roles/L2_compliance/nist_800_53/si-4/tasks/lapi_port.yml"
AGENT_TASKS="$ROOT/roles/L2_compliance/nist_800_53/si-4/tasks/agent.yml"
BOUNCER_TASKS="$ROOT/roles/L2_compliance/nist_800_53/si-4/tasks/bouncer.yml"
GROUP_VARS="$ROOT/inventory/group_vars/all/main.yml"

# Static checks on the single variable and no hardcoded 8088.
check "crowdsec_lapi_port defaults to 8088" grep -qE '^crowdsec_lapi_port:[[:space:]]*8088([[:space:]]|$)' "$GROUP_VARS"
check "agent.yml uses crowdsec_lapi_port (no hardcoded 8088)" bash -c "grep -q 'crowdsec_lapi_port' '$AGENT_TASKS' && ! grep -q '127\.0\.0\.1:8088' '$AGENT_TASKS'"

if [ ! -f "$TASKS" ]; then
  echo "FAIL: missing $TASKS"
  exit 1
fi

mkdir -p "$WORK/bin" "$WORK/etc/bouncers" "$WORK/state"
printf '[all]\nhost-x ansible_connection=local ansible_python_interpreter=/usr/bin/python3\n' >"$WORK/inv.ini"

# Pick a free local port for the mock LAPI server.
PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')"

# Mock LAPI server: serves /health (200) and /v1/decisions (200 only with expected X-Api-Key).
cat >"$WORK/mock_lapi.py" <<'PY'
import http.server, os, sys

port = int(sys.argv[1])
log_path = sys.argv[2]
state_dir = sys.argv[3]
expected_key = sys.argv[4]

def log(msg):
    with open(log_path, "a", encoding="utf-8") as f:
        f.write(msg + "\n")

class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, format, *args):
        pass
    def do_GET(self):
        if self.path == "/health":
            if os.path.exists(os.path.join(state_dir, "health_fail")):
                self.send_response(503)
                self.end_headers()
                return
            log("lapi health")
            self.send_response(200)
            self.end_headers()
            self.wfile.write(b"ok")
            return
        if self.path.startswith("/v1/decisions"):
            key = self.headers.get("X-Api-Key", "")
            if os.path.exists(os.path.join(state_dir, "bouncer_auth_fail")) or key != expected_key:
                log("lapi decisions 403")
                self.send_response(403)
                self.end_headers()
                return
            log("lapi decisions 200")
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            self.wfile.write(b"[]")
            return
        self.send_response(404)
        self.end_headers()

http.server.HTTPServer(("127.0.0.1", port), Handler).serve_forever()
PY
python3 "$WORK/mock_lapi.py" "$PORT" "$WORK/calls.log" "$WORK/state" "test-bouncer-secret-key" &
MOCK_PID=$!
sleep 0.2

# Stand-in cscli.
cat >"$WORK/bin/cscli" <<STUB
#!/bin/sh
echo "cscli \$*" >>"$WORK/calls.log"
case "\$*" in
  "lapi status")
    if [ -e "$WORK/state/agent_auth_fail" ]; then
      echo "failed to connect to LAPI" >&2
      exit 1
    fi
    grep -q "url: http://127.0.0.1:$PORT" "$WORK/etc/local_api_credentials.yaml" || {
      echo "wrong url in credentials" >&2
      exit 1
    }
    echo "You can successfully interact with Local API (LAPI)"
    exit 0
    ;;
  "bouncers list -o json")
    now="\$(date -u +%Y-%m-%dT%H:%M:%S.000000000Z)"
    if [ -e "$WORK/state/bouncer_auth_fail" ]; then
      # The edge's bouncer keeps pulling; it says nothing about the firewall bouncer.
      echo "[{\"name\":\"cs-firewall-bouncer-1700000000\",\"revoked\":false,\"last_pull\":\"2020-01-01T00:00:00Z\"},{\"name\":\"caddy-edge\",\"revoked\":false,\"last_pull\":\"\$now\"}]"
    else
      echo "[{\"name\":\"cs-firewall-bouncer-1700000000\",\"revoked\":false,\"last_pull\":\"\$now\"}]"
    fi
    exit 0
    ;;
  "bouncers list -o raw")
    cat "$WORK/state/bouncers_list"
    exit 0
    ;;
  "bouncers add firewall-bouncer -o raw")
    echo "new-generated-secret-key"
    exit 0
    ;;
esac
exit 0
STUB
chmod +x "$WORK/bin/cscli"

# Stand-in systemctl (records restarts; responds cleanly to Ansible's systemd module).
cat >"$WORK/bin/systemctl" <<STUB
#!/bin/sh
echo "systemctl \$*" >>"$WORK/calls.log"
case "\$1" in
  show)
    printf 'ActiveState=active\nSubState=running\nLoadState=loaded\nUnitFileState=enabled\n'
    exit 0
    ;;
  is-active) echo "active"; exit 0 ;;
  is-enabled) echo "enabled"; exit 0 ;;
  restart|start|stop|reload|daemon-reload|enable) exit 0 ;;
esac
exit 0
STUB
chmod +x "$WORK/bin/systemctl"

reset_files() {
  cat >"$WORK/etc/config.yaml.local" <<'EOF'
common:
  log_level: info
  daemonize: true
api:
  client:
    credentials_path: /etc/crowdsec/local_api_credentials.yaml
  server:
    listen_uri: 127.0.0.1:8080
    profiles_path: /etc/crowdsec/profiles.yaml
EOF
  chmod 0640 "$WORK/etc/config.yaml.local"

  cat >"$WORK/etc/local_api_credentials.yaml" <<'EOF'
url: http://127.0.0.1:8080
login: test-machine-secret-login
password: test-machine-secret-password
EOF
  chmod 0600 "$WORK/etc/local_api_credentials.yaml"

  cat >"$WORK/etc/bouncers/crowdsec-firewall-bouncer.yaml" <<'EOF'
mode: iptables
api_url: http://127.0.0.1:8080/
api_key: test-bouncer-secret-key
EOF
  chmod 0600 "$WORK/etc/bouncers/crowdsec-firewall-bouncer.yaml"

  printf 'name,ip_address,valid,last_pull,type,version,auth_type\ncs-firewall-bouncer-1700000000,127.0.0.1,true,now,crowdsec-firewall-bouncer,v0.0.31,api-key\n' >"$WORK/state/bouncers_list"
}

cat >"$WORK/play.yml" <<PLAY
- hosts: all
  gather_facts: false
  become: false
  vars:
    crowdsec_mode: enforcement
    crowdsec_lapi_port: $PORT
    crowdsec_config_local_path: "$WORK/etc/config.yaml.local"
    crowdsec_local_api_credentials_path: "$WORK/etc/local_api_credentials.yaml"
    crowdsec_bouncer_config_path: "$WORK/etc/bouncers/crowdsec-firewall-bouncer.yaml"
    ansible_facts:
      distribution: "{{ test_distro | default('Ubuntu') }}"
      distribution_major_version: "{{ test_major | default('24') }}"
  tasks:
    - ansible.builtin.include_tasks: "$TASKS"
PLAY

play() {
  (cd "$ROOT" && PATH="$WORK/bin:$PATH" ANSIBLE_CONFIG="$ROOT/ansible.cfg" \
    "$ROOT/tools/bin/uv" run --locked ansible-playbook -i "$WORK/inv.ini" "$WORK/play.yml" "$@")
}

# 1. Pre-existing host on port 8080 -> aligned to $PORT, secrets untouched/unprinted, mode preserved, proper order.
reset_files
: >"$WORK/calls.log"
out="$(play --diff 2>&1)"
rc=$?
check "upgrade run succeeds" test $rc -eq 0
[ $rc -eq 0 ] || echo "$out" | tail -25

check "config.yaml.local updated to target port" grep -q "listen_uri: 127.0.0.1:$PORT" "$WORK/etc/config.yaml.local"
check "local_api_credentials.yaml updated to target port" grep -q "url: http://127.0.0.1:$PORT" "$WORK/etc/local_api_credentials.yaml"
check "bouncer yaml updated to target port" grep -q "api_url: http://127.0.0.1:$PORT/" "$WORK/etc/bouncers/crowdsec-firewall-bouncer.yaml"
check "agent login preserved" grep -q 'login: test-machine-secret-login' "$WORK/etc/local_api_credentials.yaml"
check "agent password preserved" grep -q 'password: test-machine-secret-password' "$WORK/etc/local_api_credentials.yaml"
check "bouncer api_key preserved" grep -q 'api_key: test-bouncer-secret-key' "$WORK/etc/bouncers/crowdsec-firewall-bouncer.yaml"
check "credentials mode preserved (600)" test "$(stat -c '%a' "$WORK/etc/local_api_credentials.yaml")" = "600"
check "bouncer config mode preserved (600)" test "$(stat -c '%a' "$WORK/etc/bouncers/crowdsec-firewall-bouncer.yaml")" = "600"
check "no secret leaked in output" bash -c "! grep -Eq 'test-machine-secret-login|test-machine-secret-password|test-bouncer-secret-key' <<<\"\$1\"" _ "$out"

# Order check: restart crowdsec -> health -> restart bouncer.
l_cs="$(grep -n 'systemctl restart crowdsec$' "$WORK/calls.log" | head -1 | cut -d: -f1)"
l_health="$(grep -n 'lapi health' "$WORK/calls.log" | head -1 | cut -d: -f1)"
l_bouncer="$(grep -n 'systemctl restart crowdsec-firewall-bouncer$' "$WORK/calls.log" | head -1 | cut -d: -f1)"
check "crowdsec restarted before LAPI health wait" bash -c "[ -n '$l_cs' ] && [ -n '$l_health' ] && [ '$l_cs' -lt '$l_health' ]"
check "LAPI health wait completed before bouncer restart" bash -c "[ -n '$l_health' ] && [ -n '$l_bouncer' ] && [ '$l_health' -lt '$l_bouncer' ]"
check "agent auth check ran" grep -q 'cscli lapi status' "$WORK/calls.log"
check "bouncer auth check ran" grep -q 'cscli bouncers list -o json' "$WORK/calls.log"

# 2. Second run is idempotent (changed=0).
: >"$WORK/calls.log"
out="$(play 2>&1)"
rc=$?
check "second run succeeds" test $rc -eq 0
check "second run changed=0" grep -q 'changed=0' <<<"$out"
check "second run does not restart crowdsec" bash -c "! grep -q 'systemctl restart crowdsec' '$WORK/calls.log'"

# 3. CHECK=1 (--check --diff) on drifted host succeeds without modifying files or leaking secrets.
reset_files
: >"$WORK/calls.log"
out="$(play --check --diff 2>&1)"
rc=$?
check "check mode succeeds" test $rc -eq 0
[ $rc -eq 0 ] || echo "$out" | tail -25
check "check mode does not modify credentials" grep -q 'url: http://127.0.0.1:8080' "$WORK/etc/local_api_credentials.yaml"
check "check mode does not modify bouncer config" grep -q 'api_url: http://127.0.0.1:8080/' "$WORK/etc/bouncers/crowdsec-firewall-bouncer.yaml"
check "check mode does not restart services" bash -c "! grep -q 'systemctl restart' '$WORK/calls.log'"
check "check mode leaks no secrets" bash -c "! grep -Eq 'test-machine-secret-login|test-machine-secret-password|test-bouncer-secret-key' <<<\"\$1\"" _ "$out"

# 4. Debian 13 has no bouncer.
reset_files
rm -f "$WORK/etc/bouncers/crowdsec-firewall-bouncer.yaml"
: >"$WORK/calls.log"
out="$(play -e test_distro=Debian -e test_major=13 2>&1)"
rc=$?
check "Debian 13 run succeeds" test $rc -eq 0
check "Debian 13 aligns agent credentials" grep -q "url: http://127.0.0.1:$PORT" "$WORK/etc/local_api_credentials.yaml"
check "Debian 13 skips bouncer restart" bash -c "! grep -q 'crowdsec-firewall-bouncer' '$WORK/calls.log'"
check "Debian 13 skips bouncer auth check" bash -c "! grep -q 'bouncers list -o json' '$WORK/calls.log'"

# 5. Auth failures fail clearly with no secret leak.
reset_files
touch "$WORK/state/agent_auth_fail"
out="$(play 2>&1)"
rc=$?
rm -f "$WORK/state/agent_auth_fail"
check "agent auth failure fails playbook" test $rc -ne 0
check "agent auth failure message is clear" grep -qi 'agent failed to authenticate' <<<"$out"

touch "$WORK/state/bouncer_auth_fail"
out="$(play 2>&1)"
rc=$?
rm -f "$WORK/state/bouncer_auth_fail"
check "bouncer auth failure fails playbook" test $rc -ne 0
check "bouncer auth failure message is clear" grep -qi 'bouncer failed to authenticate' <<<"$out"
check "bouncer auth failure leaks no secrets" bash -c "! grep -q 'test-bouncer-secret-key' <<<\"\$1\"" _ "$out"

# 6. Static check on bouncer.yml: must not match only literal 'firewall-bouncer' substring and must not leak api_key.
check "bouncer.yml checks existing bouncers beyond literal name" bash -c "! grep -q \"'firewall-bouncer' not in crowdsec_bouncers_list.stdout\" '$BOUNCER_TASKS'"
check "bouncer.yml writes generated api_key with no_log" bash -c "grep -q 'no_log: true' '$BOUNCER_TASKS' && grep -q 'api_key:' '$BOUNCER_TASKS'"

exit $fail
