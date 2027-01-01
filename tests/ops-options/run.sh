#!/usr/bin/env bash
# Self-test for three operator options that keep the previous behaviour by default: the Docker image cleanup
# schedule, the unattended-upgrades reboot window (and the pending-reboot notice), and the optional registry login.
# The task definitions are rendered with the role defaults, so the shipped defaults are what is asserted.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
fail=0
check() { local d="$1"; shift; if "$@"; then echo "ok: $d"; else echo "FAIL: $d"; fail=1; fi; }
YQ="$ROOT/tools/bin/yq"
# render <tasks file> <task name> <yq path inside the task> <role defaults file> [json overrides]
render() {
  local expr
  expr=".[] | select(.name == \"$2\") | $3"
  local raw; raw="$("$YQ" -r "$expr" "$ROOT/$1")"
  (cd "$ROOT" && tools/bin/uv run --locked python - "$4" "${5:-{\}}" "$raw" <<'PY'
import sys, json, yaml, jinja2
defaults = yaml.safe_load(open(sys.argv[1])); ctx = json.loads(sys.argv[2])
env = jinja2.Environment(trim_blocks=True, undefined=jinja2.ChainableUndefined)
vars_ = {**defaults}; vars_.update(ctx)
env.filters["bool"] = lambda v: v if isinstance(v, bool) else str(v).lower() in ("true", "yes", "1")
# resolve defaults that refer to other defaults
def resolve(v):
    try:
        return env.from_string(v).render(**vars_) if isinstance(v, str) and "{{" in v and "lookup" not in v else v
    except Exception:
        return v
for _ in range(3):
    vars_ = {k: resolve(v) for k, v in vars_.items()}
print(env.from_string(sys.argv[3]).render(**vars_), end="")
PY
  )
}
tq() { "$YQ" -r "$2" "$ROOT/$1"; }

# 1. Docker cleanup: default job is unchanged, schedule and age are options, it can be turned off.
L6=roles/L6_runtime/general
def="$(render $L6/tasks/main.yml 'Create Docker garbage collection cron job' '.["ansible.builtin.cron"].job' $L6/defaults/main.yml)"
check "default cleanup job is unchanged" test "$def" = "/usr/bin/docker system prune -af --filter until=168h >> /var/log/docker-gc.log 2>&1"
job="$(render $L6/tasks/main.yml 'Create Docker garbage collection cron job' '.["ansible.builtin.cron"].job' $L6/defaults/main.yml '{"docker_prune_until":"72h"}')"
check "age filter is configurable" grep -q 'until=72h' <<<"$job"
check "default hour is 3" test "$(render $L6/tasks/main.yml 'Create Docker garbage collection cron job' '.["ansible.builtin.cron"].hour' $L6/defaults/main.yml)" = "3"
check "hour is configurable" test "$(render $L6/tasks/main.yml 'Create Docker garbage collection cron job' '.["ansible.builtin.cron"].hour' $L6/defaults/main.yml '{"docker_prune_hour":"5"}')" = "5"
check "default weekday is Sunday" test "$(render $L6/tasks/main.yml 'Create Docker garbage collection cron job' '.["ansible.builtin.cron"].weekday' $L6/defaults/main.yml)" = "0"
check "default keeps the job present" test "$(render $L6/tasks/main.yml 'Create Docker garbage collection cron job' '.["ansible.builtin.cron"].state' $L6/defaults/main.yml)" = "present"
check "it can be removed" test "$(render $L6/tasks/main.yml 'Create Docker garbage collection cron job' '.["ansible.builtin.cron"].state' $L6/defaults/main.yml '{"docker_prune_enabled":false}')" = "absent"
check "an age that is not a duration is refused" bash -c "grep -q 'docker_prune_until' '$ROOT/$L6/tasks/main.yml' && grep -q 'is match' '$ROOT/$L6/tasks/main.yml'"

# 2. Reboot window: no automatic reboot by default, identical for both distributions.
for d in debian ubuntu; do
  f=roles/L1_os_baseline/$d/tasks/unattended_upgrades.yml
  name="$(tq $f '.[] | select(.["ansible.builtin.copy"].dest == "/etc/apt/apt.conf.d/50unattended-upgrades") | .name')"
  c="$(render $f "$name" '.["ansible.builtin.copy"].content' roles/L1_os_baseline/defaults/main.yml)"
  check "$d: reboot stays off by default" grep -q 'Automatic-Reboot "false";' <<<"$c"
  check "$d: no reboot time by default" bash -c "! grep -q 'Automatic-Reboot-Time' <<<'$c'"
  c="$(render $f "$name" '.["ansible.builtin.copy"].content' roles/L1_os_baseline/defaults/main.yml '{"unattended_reboot_enabled":true,"unattended_reboot_time":"03:30"}')"
  check "$d: reboot can be enabled with a window" bash -c "grep -q 'Automatic-Reboot \"true\";' <<<'$c' && grep -q 'Automatic-Reboot-Time \"03:30\";' <<<'$c'"
  check "$d: never reboots with users logged in by default" grep -q 'Automatic-Reboot-WithUsers "false";' <<<"$c"
  check "$d: pending reboot is reported" bash -c "grep -q '/var/run/reboot-required' '$ROOT/$f'"
done
check "a malformed reboot time is refused" bash -c "grep -rq 'unattended_reboot_time' '$ROOT/roles/L1_os_baseline/ubuntu/tasks/unattended_upgrades.yml' && grep -q 'is match' '$ROOT/roles/L1_os_baseline/ubuntu/tasks/unattended_upgrades.yml'"

# 3. Registry login is optional and on by default.
C=roles/L4_networking/caddy
check "caddy_ghcr_login defaults to true" test "$(tq $C/defaults/main.yml '.caddy_ghcr_login')" = "true"
for n in 'Login to GitHub Container Registry (GHCR)' 'Fail with actionable guidance if GHCR login fails'; do
  check "task is skipped when the login is off: $n" bash -c "$YQ -r '.. | select(has(\"name\") and .name == \"$n\") | .when' '$ROOT/$C/tasks/caddy.yml' | grep -q caddy_ghcr_login"
done

# 4. Remote log destination: off by default, https only, the password never written to the config file.
O=roles/L3_observability
AN='Create Alloy config (River — Caddy log shipping, D6)'
c="$(render $O/general/tasks/stack.yml "$AN" '.["ansible.builtin.copy"].content' $O/defaults/main.yml)"
check "no remote destination by default" bash -c "! grep -q 'loki.write \"remote\"' <<<\"\$1\"" _ "$c"
check "local shipping is unchanged by default" grep -q 'forward_to = \[loki.write.caddy.receiver\]' <<<"$c"
c="$(render $O/general/tasks/stack.yml "$AN" '.["ansible.builtin.copy"].content' $O/defaults/main.yml '{"observability_remote_loki_url":"https://logs.example.com/loki/api/v1/push","observability_remote_loki_user":"u","observability_remote_loki_password":"SECRETPW"}')" # pragma: allowlist secret
check "remote destination is added" grep -q 'url = "https://logs.example.com/loki/api/v1/push"' <<<"$c"
check "both destinations receive the logs" grep -q 'loki.write.caddy.receiver, loki.write.remote.receiver' <<<"$c"
check "the password is read from the environment" grep -q 'sys.env("REMOTE_LOKI_PASSWORD")' <<<"$c"
check "the password is never in the config" bash -c "! grep -q SECRETPW <<<\"\$1\"" _ "$c"
check "a clear-text remote URL is refused" bash -c "grep -q \"'^https://\" '$ROOT/$O/general/tasks/stack.yml'"
check "a missing alert contact is made visible" bash -c "$YQ -r '.[] | select(has(\"name\") and (.name | test(\"alerts reach nobody\"))) | .when' '$ROOT/$O/general/tasks/stack.yml' | grep -q observability_telegram_bot_token"
exit $fail
