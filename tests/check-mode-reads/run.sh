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
