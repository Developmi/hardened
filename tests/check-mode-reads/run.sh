#!/usr/bin/env bash
# Self-test: the shared userns detection reads the host with `command` tasks. In check mode Ansible
# skips a command unless it sets `check_mode: false`; a skipped read makes the owner of every
# bind-mounted path resolve to the container uid (1337) instead of the remapped one (101337), so a
# --check --diff run reports ownership changes that a real run does not make.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
"$ROOT/tools/bin/uv" run --locked --project "$ROOT" python - "$ROOT/roles/_shared/userns_detect.yml" <<'PY'
import sys, yaml
bad = [t.get("name", "?") for t in yaml.safe_load(open(sys.argv[1]))
       if any(k in t for k in ("ansible.builtin.command", "ansible.builtin.shell", "command", "shell"))
       and t.get("check_mode") is not False]
for n in bad:
    print(f"FAIL - read task runs only outside check mode: {n}")
if not bad:
    print("ok   - every read in userns_detect.yml also runs in check mode")
sys.exit(1 if bad else 0)
PY
rc=$?

# A first deploy on a host with no backups yet: in check mode the restic binary and the timer units
# do not exist, so the tasks that act on them must tolerate that instead of failing the simulation.
"$ROOT/tools/bin/uv" run --locked --project "$ROOT" python - "$ROOT/roles/L6_runtime/backup/tasks" <<'PY'
import sys, yaml, pathlib
d = pathlib.Path(sys.argv[1]); bad = []
for f in ("engine.yml", "deploy_from_profile.yml", "restore_verify.yml", "systemd.yml"):
    for t in yaml.safe_load((d / f).read_text()):
        sd = t.get("ansible.builtin.systemd") or t.get("ansible.builtin.systemd_service")
        if sd and sd.get("state") in ("started", "stopped") and "ansible_check_mode" not in str(t.get("failed_when", "")):
            bad.append(f"{f}: {t.get('name')}: a unit created by this run does not exist in check mode")
for t in yaml.safe_load((d / "install.yml").read_text()):
    if t.get("name", "").startswith("Set Restic binary permissions") \
            and "ansible_check_mode" not in str(t.get("when", "")):
        bad.append(f"install.yml: {t['name']}: the binary does not exist yet in check mode")
for n in bad:
    print(f"FAIL - {n}")
if not bad:
    print("ok   - a first backup deploy can be simulated in check mode")
sys.exit(1 if bad else 0)
PY
rc2=$?

# The Tailscale ACL play on a brain exchanges an OAuth client for a short-lived token before it
# validates and applies the policy. A skipped exchange in check mode left the token undefined and
# aborted the whole simulation; the exchange and the policy validation are read-only calls, only
# the apply must stay skipped.
"$ROOT/tools/bin/uv" run --locked --project "$ROOT" python - "$ROOT/playbooks/l2/hardening.yml" <<'PY'
import sys, yaml
def walk(tasks):
    for t in tasks:
        yield t
        for k in ("block", "rescue", "always"):
            yield from walk(t.get(k, []))
bad = []
for play in yaml.safe_load(open(sys.argv[1])):
    for t in walk(play.get("tasks", []) + play.get("pre_tasks", [])):
        n = t.get("name", "")
        if n.startswith(("Exchange ACL OAuth client", "Validate Tailscale ACL policy")) and t.get("check_mode") is not False:
            bad.append(f"{n}: skipped in check mode, the simulation then aborts on the missing token")
        if n.startswith("Apply Tailscale ACLs") and t.get("check_mode") is False:
            bad.append(f"{n}: must not apply in check mode")
for n in bad:
    print(f"FAIL - {n}")
if not bad:
    print("ok   - the ACL token exchange runs in check mode and the apply does not")
sys.exit(1 if bad else 0)
PY
rc3=$?

# The exporters must bind to the Tailscale address. That address is a fact only the L2 play sets, so
# a monitoring deploy run on its own fell back to loopback and the scrape targets stayed down. The
# exporters tasks read it themselves, also in check mode.
"$ROOT/tools/bin/uv" run --locked --project "$ROOT" python - "$ROOT/roles/L3_observability/general/tasks/exporters.yml" <<'PY'
import sys, yaml
tasks = yaml.safe_load(open(sys.argv[1]))
reads = [t for t in tasks if "tailscale" in str(t.get("ansible.builtin.command", "")) and "ip" in str(t.get("ansible.builtin.command", ""))]
bad = []
if not reads:
    bad.append("exporters.yml does not read the Tailscale address itself (loopback fallback)")
elif reads[0].get("check_mode") is not False:
    bad.append("the Tailscale address read is skipped in check mode")
if not any("observability_exporter_bind_ip" in str(t.get("ansible.builtin.set_fact", "")) for t in tasks):
    bad.append("the exporter bind address is never set from it")
for n in bad:
    print(f"FAIL - {n}")
if not bad:
    print("ok   - the exporters bind to the Tailscale address read from the host")
sys.exit(1 if bad else 0)
PY
rc4=$?

# First monitoring deploy on a host without exporters: the compose directory only exists after the real
# run creates it, so the compose tasks must be skipped in check mode until it does.
"$ROOT/tools/bin/uv" run --locked --project "$ROOT" python - "$ROOT/roles/L3_observability/general/tasks/exporters.yml" <<'PY'
import sys, yaml
bad = [t.get("name", "?") for t in yaml.safe_load(open(sys.argv[1]))
       if "community.docker.docker_compose_v2" in t and "ansible_check_mode" not in str(t.get("when", ""))]
for n in bad:
    print(f"FAIL - {n}: runs in check mode before its compose directory exists")
if not bad:
    print("ok   - the exporters compose tasks tolerate a first deploy in check mode")
sys.exit(1 if bad else 0)
PY
rc5=$?
exit $((rc | rc2 | rc3 | rc4 | rc5))
