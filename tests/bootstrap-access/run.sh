#!/usr/bin/env bash
# Self-test for `make lock-bootstrap-access`: stand-ins for sshd, systemctl, usermod, getent and passwd record
# every call, so the test proves what is changed, what is refused and that check mode and a second run change nothing.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
fail=0
check() { local d="$1"; shift; if "$@"; then echo "ok: $d"; else echo "FAIL: $d"; fail=1; fi; }
play() { (cd "$ROOT" && PATH="$WORK/bin:$PATH" ANSIBLE_CONFIG="$ROOT/ansible.cfg" "$ROOT/tools/bin/uv" run --locked ansible-playbook -i "$WORK/inv.ini" playbooks/ops/lock-bootstrap-access.yml --limit host-x -e ansible_become=false -e ansible_user=keeper -e bootstrap_sshd_dir="$WORK/sshd.d" "$@"); }

mkdir -p "$WORK/bin" "$WORK/state" "$WORK/sshd.d"
printf '[all]\nhost-x ansible_connection=local ansible_python_interpreter=/usr/bin/python3\n' >"$WORK/inv.ini"
echo "PermitRootLogin yes" >"$WORK/sshd.d/10-bootstrap-root.conf"
echo "Port 22" >"$WORK/sshd.d/20-keep.conf"
printf 'keeper:x:1:1::/home/keeper:/bin/bash\nold:x:2:2::/home/old:/bin/bash\ndone:x:3:3::/home/done:/usr/sbin/nologin\n' >"$WORK/state/passwd"
printf 'old P\nkeeper P\ndone L\n' >"$WORK/state/status"
printf 'agent.service\n' >"$WORK/state/enabled"

cat >"$WORK/bin/getent" <<STUB
#!/bin/sh
grep "^\$2:" "$WORK/state/passwd"
STUB
cat >"$WORK/bin/passwd" <<STUB
#!/bin/sh
grep "^\$2 " "$WORK/state/status" | awk '{print \$1, \$2}'
STUB
cat >"$WORK/bin/usermod" <<STUB
#!/bin/sh
echo "usermod \$*" >>"$WORK/calls.log"
STUB
cat >"$WORK/bin/sshd" <<STUB
#!/bin/sh
echo "sshd \$*" >>"$WORK/calls.log"
case "\$1" in -T) printf 'allowusers keeper@100.64.0.0/10\nallowusers other@100.64.0.0/10\npermitrootlogin no\n';; esac
exit 0
STUB
cat >"$WORK/bin/systemctl" <<STUB
#!/bin/sh
echo "systemctl \$*" >>"$WORK/calls.log"
case "\$1" in is-enabled) grep -qx "\$2" "$WORK/state/enabled";; esac
STUB
chmod +x "$WORK"/bin/*
changes() { grep -Eq '^(usermod|systemctl (disable|reload))' "$WORK/calls.log"; }
vars='{"bootstrap_ssh_files":["10-bootstrap-root.conf"],"bootstrap_lock_users":["old","done"],"bootstrap_disable_units":["agent.service","missing.timer"]}'

: >"$WORK/calls.log"
play --check -e "$vars" >"$WORK/out1" 2>&1
check "check mode changes nothing" bash -c "! grep -Eq '^(usermod|systemctl (disable|reload))' '$WORK/calls.log'"
check "check mode keeps the sshd file" test -f "$WORK/sshd.d/10-bootstrap-root.conf"

: >"$WORK/calls.log"
play -e "$vars" >"$WORK/out2" 2>&1
check "real run succeeds" grep -q 'failed=0' "$WORK/out2"
check "the bootstrap sshd file is removed" test ! -e "$WORK/sshd.d/10-bootstrap-root.conf"
check "other sshd files are kept" test -f "$WORK/sshd.d/20-keep.conf"
check "sshd config is validated and reloaded" bash -c "grep -q '^sshd -t' '$WORK/calls.log' && grep -q '^systemctl reload ssh' '$WORK/calls.log'"
check "an open account is locked, expired and given no shell" grep -Eq '^usermod .*--lock.*--expiredate 1.*--shell /usr/sbin/nologin old' "$WORK/calls.log"
check "an account that is already locked is left alone" bash -c "! grep -q 'usermod.* done' '$WORK/calls.log'"
check "an enabled unit is disabled and stopped" grep -q '^systemctl disable --now agent.service' "$WORK/calls.log"
check "a unit that is not enabled is left alone" bash -c "! grep -q 'disable --now missing.timer' '$WORK/calls.log'"

echo "PermitRootLogin yes" >"$WORK/sshd.d/10-bootstrap-root.conf"
for bad in '{"bootstrap_lock_users":["keeper"]}' '{"bootstrap_lock_users":["other"]}' '{"bootstrap_ssh_files":["../x.conf"]}' '{"bootstrap_ssh_files":["/etc/passwd"]}'; do
    : >"$WORK/calls.log"
    play --check -e "$bad" >"$WORK/out3" 2>&1
    check "refused: $bad" bash -c "! grep -q 'failed=0' '$WORK/out3'"
done
check "a refused run changed nothing" bash -c "! grep -Eq '^(usermod|systemctl (disable|reload))' '$WORK/calls.log'"
exit "$fail"
