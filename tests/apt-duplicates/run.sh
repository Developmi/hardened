#!/usr/bin/env bash
# Self-test: the duplicate .list of a vendor repository goes away only when the deb822 source exists, check
# mode removes nothing, and the Docker and Tailscale tasks use it before they refresh apt.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
fail=0
check() { local d="$1"; shift; if "$@"; then echo "ok: $d"; else echo "FAIL: $d"; fail=1; fi; }
printf '[local]\nlocalhost ansible_connection=local ansible_python_interpreter=/usr/bin/python3\n' >"$WORK/inv.ini"
cat >"$WORK/play.yml" <<PB
- hosts: localhost
  gather_facts: false
  tasks:
    - ansible.builtin.include_tasks: $ROOT/roles/_shared/remove_legacy_apt_list.yml
PB
pb() { (cd "$ROOT" && ANSIBLE_CONFIG="$ROOT/ansible.cfg" timeout 300 "$ROOT/tools/bin/uv" run --locked ansible-playbook -i "$WORK/inv.ini" "$WORK/play.yml" -e ansible_become=false -e apt_sources_dir="$WORK" -e apt_list_name=docker "$@" >/dev/null 2>&1); }
touch "$WORK/docker.list"
pb; check "a .list without a deb822 source is kept" test -e "$WORK/docker.list"
touch "$WORK/docker.sources" "$WORK/other.list"
pb --check; check "check mode removes nothing" test -e "$WORK/docker.list"
pb; check "the duplicate .list is removed" test ! -e "$WORK/docker.list"
check "the deb822 source stays" test -e "$WORK/docker.sources"
check "other lists stay" test -e "$WORK/other.list"
for f in L6_runtime/general/tasks/main.yml L2_compliance/general/tasks/tailscale/main.yml; do
  check "$f removes its duplicate before refreshing apt" bash -c \
    "awk '/remove_legacy_apt_list/{seen=1} /name: Refresh apt cache safely/{exit !seen}' '$ROOT/roles/$f'"
  # A dynamic include passes --tags to its tasks only through apply.
  check "$f runs it under --tags too" bash -c "grep -A3 'file: .*remove_legacy_apt_list' '$ROOT/roles/$f' | grep -q 'apply:'"
done
# Every include of a shared task file resolves from the role that runs it (role_path is the outermost
# folder under roles/ that has tasks/).
while IFS=: read -r file rel; do
  role="$(dirname "$file")"
  r="$role"; while [ "$r" != "$ROOT/roles" ]; do [ -d "$r/tasks" ] && role="$r"; r="$(dirname "$r")"; done
  check "${file#"$ROOT"/} includes an existing $rel" test -f "$role/$rel"
done < <(grep -rnoE 'role_path \}\}/[^ "]*_shared/[^ "]+\.yml' "$ROOT/roles" | sed -E 's/:[0-9]+:role_path \}\}\//:/')

exit "$fail"
