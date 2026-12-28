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
exit $((rc | rc2))
