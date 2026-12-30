#!/usr/bin/env bash
# Self-test for the CrowdSec trusted range: alerts from the admin range are kept but never become a ban,
# the default remediations stay for everyone else, a ban already held on a trusted address is purged once,
# the range can be narrowed, and a second run changes nothing. A recording stand-in for cscli stands in
# for the agent, so no CrowdSec is needed.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
fail=0
check() { local d="$1"; shift; if "$@"; then echo "ok: $d"; else echo "FAIL: $d"; fail=1; fi; }
TASKS="$ROOT/roles/L2_compliance/nist_800_53/si-4/tasks/trusted.yml"

mkdir -p "$WORK/bin" "$WORK/state"
printf '[all]\nhost-x ansible_connection=local ansible_python_interpreter=/usr/bin/python3\n' >"$WORK/inv.ini"
# The stand-in reports one held decision the first time a range is purged and none afterwards.
cat >"$WORK/bin/cscli" <<STUB
#!/bin/sh
echo "\$*" >>"$WORK/calls.log"
case "\$*" in
  "decisions delete"*)
    range="\$4"
    f="$WORK/state/\$(echo "\$range" | tr '/' '_')"
    if [ -e "\$f" ]; then echo "0 decision(s) deleted"; else : >"\$f"; echo "1 decision(s) deleted"; fi;;
esac
STUB
chmod +x "$WORK/bin/cscli"
cat >"$WORK/play.yml" <<PLAY
- hosts: all
  gather_facts: false
  become: false
  vars:
    dir_mode_default: "0755"
    file_mode_default: "0644"
    crowdsec_profiles_path: "$WORK/profiles.yaml"
    crowdsec_ban_duration: 4h
    role_path: "$ROOT/roles/L2_compliance"
  tasks:
    - ansible.builtin.include_tasks: "$TASKS"
  handlers:
    - name: Restart CrowdSec
      ansible.builtin.command: "true"
PLAY
play() { (cd "$ROOT" && PATH="$WORK/bin:$PATH" ANSIBLE_CONFIG="$ROOT/ansible.cfg" "$ROOT/tools/bin/uv" run --locked ansible-playbook -i "$WORK/inv.ini" "$WORK/play.yml" "$@"); }

# 1. The default range is the admin range.
out="$(play -e '{"crowdsec_trusted_cidrs": ["100.64.0.0/10"]}' 2>&1)"
rc=$?
check "first run succeeds" test $rc -eq 0
[ $rc -eq 0 ] || echo "$out" | tail -20
P="$WORK/profiles.yaml"
check "trusted profile names the range" grep -q 'IpInRange(Alert.GetValue(), "100.64.0.0/10")' "$P"
check "trusted profile makes no decision" grep -Eq '^decisions: \[\]' "$P"
check "trusted profile comes first" bash -c "[ \$(grep -n 'trusted_range_no_remediation' '$P' | head -1 | cut -d: -f1) -lt \$(grep -n 'default_ip_remediation' '$P' | head -1 | cut -d: -f1) ]"
check "default IP ban is kept" grep -q 'name: default_ip_remediation' "$P"
check "default range ban is kept" grep -q 'name: default_range_remediation' "$P"
check "ban duration is configurable" grep -q 'duration: 4h' "$P"
check "held bans in the range are purged" grep -q 'decisions delete --range 100.64.0.0/10 --contained' "$WORK/calls.log"

# 2. A second run changes nothing.
out="$(play -e '{"crowdsec_trusted_cidrs": ["100.64.0.0/10"]}' 2>&1)"
check "second run changes nothing" grep -q 'changed=0' <<<"$out"

# 3. Narrowing to two admin nodes: only those are trusted, only those are purged.
: >"$WORK/calls.log"
out="$(play -e '{"crowdsec_trusted_cidrs": ["100.101.102.103/32","100.101.102.104/32"]}' 2>&1)"
check "narrowed run succeeds" test $? -eq 0
check "narrowed profile lists both nodes" bash -c "grep -q '100.101.102.103/32' '$P' && grep -q '100.101.102.104/32' '$P'"
check "narrowed profile drops the wide range" bash -c "! grep -q '100.64.0.0/10' '$P'"
check "each node is purged" bash -c "grep -c 'decisions delete --range' '$WORK/calls.log' | grep -qx 2"

# 4. An empty list adds no trusted profile and purges nothing.
: >"$WORK/calls.log"
play -e '{"crowdsec_trusted_cidrs": []}' >/dev/null 2>&1
check "empty list removes the trusted profile" bash -c "! grep -q 'trusted_range_no_remediation' '$P'"
check "empty list purges nothing" test ! -s "$WORK/calls.log"

# 5. Check mode never purges.
: >"$WORK/calls.log"
rm -f "$WORK"/state/*
play --check -e '{"crowdsec_trusted_cidrs": ["100.64.0.0/10"]}' >/dev/null 2>&1
check "check mode never purges" bash -c "! grep -q 'decisions delete' '$WORK/calls.log'"

exit $fail
