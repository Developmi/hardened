#!/usr/bin/env bash
# shellcheck disable=SC2016
# Secret files of the L5 apps role (tasks/secret_files.yml) against scratch directories,
# a throwaway age key and fake values. Runs unprivileged, so ownership is checked as computed ids.
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 1
ANSIBLE=${ANSIBLE:-tools/bin/uv run --locked ansible-playbook}
SOPS=${SOPS:-$PWD/tools/bin/sops}; AGE_KEYGEN=${AGE_KEYGEN:-$PWD/tools/bin/age-keygen}
tmp=$(mktemp -d) || exit 1
trap 'rm -rf "$tmp"' EXIT
fail=0; check() { [ "$2" = "$3" ] || { echo "FAIL: $1 (got '$2', want '$3')"; fail=1; }; }

"$AGE_KEYGEN" -o "$tmp/age.key" 2>/dev/null
mkdir -p "$tmp/repo/apps/a" "$tmp/base"
rcpt=$("$AGE_KEYGEN" -y "$tmp/age.key")
printf 'creation_rules:\n  - path_regex: .*\\.sops\\.env$\n    age: %s\n' "$rcpt" >"$tmp/repo/.sops.yaml"
enc() { printf 'DB_PASSWORD=pw-one\nAPI_TOKEN=tok$en with spaces\n%s' "$1" | (cd "$tmp/repo" && "$SOPS" encrypt --filename-override apps/a/s.sops.env --input-type dotenv --output-type dotenv /dev/stdin) >"$tmp/repo/apps/a/s.sops.env"; }
enc ''
cat >"$tmp/play.yml" <<Y
- hosts: localhost
  gather_facts: false
  connection: local
  become: false
  vars:
    apps_repo_root: $tmp/repo
    apps_base_dir: $tmp/base
    apps_age_key_file: $tmp/age.key
    apps_secret_chown: false
    apps_sops_bin: $SOPS
    app: {name: a, secrets_sops: apps/a/s.sops.env, secrets_uid: {default: 10001, DB_PASSWORD: 70}}
  tasks:
    - ansible.builtin.include_role: {name: L5_apps, tasks_from: secret_files}
    - ansible.builtin.debug: {var: _secret_owner_ids}
Y
export ANSIBLE_ROLES_PATH="$PWD/roles" SOPS_AGE_KEY_FILE="$tmp/age.key" ANSIBLE_NOCOWS=1
# shellcheck disable=SC2120
run() { $ANSIBLE -i localhost, "$tmp/play.yml" -e "apps_secret_effective_uid=100000" -e "apps_secret_effective_gid=100000" "$@" >"$tmp/out" 2>&1; }
d="$tmp/base/a/secrets"

run; check "first run succeeds" $? 0
check "secrets directory mode" "$(stat -c %a "$d")" 700
check "file mode" "$(stat -c %a "$d/DB_PASSWORD")" 400
check "value without trailing newline" "$(wc -c <"$d/DB_PASSWORD")" 6
check "value kept as is" "$(cat "$d/API_TOKEN")" 'tok$en with spaces'
grep -q '"uid": 100070' "$tmp/out" || { echo "FAIL: DB_PASSWORD must belong to remap offset + 70"; fail=1; }
grep -q '"uid": 110001' "$tmp/out" || { echo "FAIL: API_TOKEN must belong to remap offset + 10001"; fail=1; }
grep -q 'pw-one\|tok\$en' "$tmp/out" && { echo "FAIL: a value reached the Ansible output"; fail=1; }

run; check "second run succeeds" $? 0
grep -q 'changed=0' "$tmp/out" || { echo "FAIL: second run must change nothing"; fail=1; }

printf 'DB_PASSWORD=pw-two\n' | (cd "$tmp/repo" && "$SOPS" encrypt --filename-override apps/a/s.sops.env --input-type dotenv --output-type dotenv /dev/stdin) >"$tmp/repo/apps/a/s.sops.env"
run; check "run after a change succeeds" $? 0
check "changed value written" "$(cat "$d/DB_PASSWORD")" pw-two
[ ! -e "$d/API_TOKEN" ] || { echo "FAIL: a secret no longer declared must be removed"; fail=1; }
check "file mode after replace" "$(stat -c %a "$d/DB_PASSWORD")" 400
[ "$(find "$d" -type f ! -name DB_PASSWORD | wc -l)" -eq 0 ] || { echo "FAIL: leftover files in secrets dir"; fail=1; }

# A service must be recreated when a secret file is newer than its container (stub docker, no daemon).
mkdir -p "$tmp/bin" "$tmp/proj"
printf 'x' >"$tmp/proj/old"; printf 'y' >"$tmp/proj/new"
touch -d '2026-01-01 00:00:00 UTC' "$tmp/proj/old"; touch -d '2026-03-01 00:00:00 UTC' "$tmp/proj/new"
cat >"$tmp/bin/docker" <<S
#!/bin/sh
case "\$*" in
  *"config --format json"*) printf '{"secrets":{"O":{"file":"$tmp/proj/old"},"N":{"file":"$tmp/proj/new"}},"services":{"fresh":{"secrets":["O"]},"stale":{"secrets":[{"source":"N"}]},"plain":{}}}';;
  *"ps -q"*) echo "c-\${*##* }";;
  inspect*) echo "2026-02-01T00:00:00.123456789Z";;
esac
S
chmod +x "$tmp/bin/docker"
check "only the service with a newer secret file is stale" "$(PATH="$tmp/bin:$PATH" python3 roles/L5_apps/files/stale-secret-services.py "$tmp/proj" p)" stale

[ -z "${DEBUG:-}" ] || grep -E "ERROR|fatal|msg" "$tmp/out" | head -5
[ $fail -eq 0 ] && echo "secret-files: ok"
exit $fail
