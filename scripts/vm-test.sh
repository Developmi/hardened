#!/usr/bin/env bash
# vm-test.sh - Run the L1/L2 Molecule playbooks against ONE throwaway QEMU VM.
# Proves what a container cannot: live auditd, sysctl, nftables and a reboot.
#
# Usage: scripts/vm-test.sh <os> [image]    (os: debian13 | ubuntu2404 | ubuntu2604)
# Image defaults to ~/.cache/hardened-vm/<os>/<os>.img (checksummed beforehand,
# never stored in git). Limits: 2 GB RAM, 2 CPUs, hard timeouts, user-mode
# network only (no bridge, no libvirt, no Tailscale), temporary SSH key.
set -uo pipefail

OS="${1:?usage: vm-test.sh <debian13|ubuntu2404|ubuntu2604> [image]}"
IMAGE="${2:-$HOME/.cache/hardened-vm/$OS/$OS.img}"
MEM_MB=2048
MIN_FREE_MB=3500
PORT="${VM_SSH_PORT:-2222}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"

[ -f "$IMAGE" ] || { echo "vm-test: image not found: $IMAGE" >&2; exit 2; }
free_mb=$(awk '/MemAvailable/ {print int($2/1024)}' /proc/meminfo)
if [ "$free_mb" -lt "$MIN_FREE_MB" ]; then
    echo "vm-test: only ${free_mb} MB available (< ${MIN_FREE_MB}); not starting a VM" >&2
    exit 3
fi

WORK="$(mktemp -d)"
PIDFILE="$WORK/qemu.pid"
# shellcheck disable=SC2329  # invoked via trap
cleanup() {
    if [ -f "$PIDFILE" ]; then kill "$(cat "$PIDFILE")" 2>/dev/null || true; sleep 2; fi
    rm -rf "$WORK"
}
trap cleanup EXIT

ssh-keygen -q -t ed25519 -N '' -f "$WORK/key" -C vm-test
cat > "$WORK/user-data" <<UD
#cloud-config
users:
  - name: automation
    sudo: ALL=(ALL) NOPASSWD:ALL
    shell: /bin/bash
    ssh_authorized_keys:
      - $(cat "$WORK/key.pub")
ssh_pwauth: false
UD
printf 'instance-id: vm-test-%s\nlocal-hostname: vm-test\n' "$OS" > "$WORK/meta-data"
xorriso -as genisoimage -quiet -volid cidata -joliet -rock \
    -output "$WORK/seed.iso" "$WORK/user-data" "$WORK/meta-data" 2>/dev/null
qemu-img create -q -f qcow2 -F qcow2 -b "$IMAGE" "$WORK/disk.qcow2" 12G

timeout 3600 qemu-system-x86_64 -enable-kvm -cpu host -m "$MEM_MB" -smp 2 \
    -display none -serial "file:$WORK/console.log" -daemonize -pidfile "$PIDFILE" \
    -drive "file=$WORK/disk.qcow2,if=virtio" \
    -drive "file=$WORK/seed.iso,if=virtio,media=cdrom,readonly=on" \
    -netdev "user,id=n0,hostfwd=tcp:127.0.0.1:${PORT}-:22" -device virtio-net-pci,netdev=n0 \
    || { echo "vm-test: qemu failed to start" >&2; exit 4; }

SSH=(ssh -i "$WORK/key" -p "$PORT" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 -o IdentitiesOnly=yes -o LogLevel=ERROR automation@127.0.0.1)
wait_ssh() {
    for _ in $(seq 1 60); do "${SSH[@]}" true 2>/dev/null && return 0; sleep 5; done
    return 1
}
wait_ssh || { echo "vm-test: SSH never came up" >&2; exit 5; }

printf '[vm]\n127.0.0.1 ansible_port=%s ansible_user=automation ansible_ssh_private_key_file=%s ansible_ssh_common_args="-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null"\n' \
    "$PORT" "$WORK/key" > "$WORK/inventory"
# The VM's SSH peer is the QEMU user-net gateway (10.0.2.2). L2 only lets SSH in over
# Tailscale by design, so run it in bootstrap mode with the gateway as controller.
# L2 rewrites authorized_keys from ssh_public_keys, so hand it the temporary key.
PUB="$(cat "$WORK/key.pub")"
printf 'ssh_public_keys:\n  dev_admin: "%s"\n  automation: "%s"\n  breakglass: "%s"\n' "$PUB" "$PUB" "$PUB" > "$WORK/keys.yml"
EXTRA=(-e bootstrap_mode=true -e controller_ip=10.0.2.2 -e ssh_allowed_sources=10.0.2.0/24 -e admin_cidr=10.0.2.0/24 -e "@$WORK/keys.yml")
UV="$ROOT/tools/bin/uv"; [ -x "$UV" ] || UV=uv
AP=("$UV" run --locked ansible-playbook -i "$WORK/inventory" "${EXTRA[@]}")
cd "$ROOT" || exit 1
rc=0
for pb in molecule/L1_os_baseline/converge.yml molecule/L2_compliance/converge.yml; do
    timeout 1200 "${AP[@]}" "$pb" || { echo "vm-test: converge failed: $pb" >&2; rc=1; break; }
done
if [ "$rc" -eq 0 ]; then
    timeout 600 "${AP[@]}" tests/vm/verify.yml || rc=1
    timeout 900 "${AP[@]}" tests/vm/docker.yml || rc=1
    timeout 900 "${AP[@]}" tests/vm/published_ports.yml || rc=1
fi
if [ "$rc" -eq 0 ]; then
    echo "vm-test: pre-reboot plain SSH check" >&2
    "${SSH[@]}" 'sudo -n true && echo sudo-ok; sudo -n nft list ruleset | grep -c dport; sudo -n fail2ban-client status sshd 2>&1 | tail -3' >&2 || echo "vm-test: plain SSH failed before reboot" >&2
    "${SSH[@]}" 'sudo -n systemctl reboot' >&2 || true
    sleep 20
    up=1
    wait_ssh || up=0
    if [ "$up" -eq 0 ]; then
        echo "vm-test: SSH did not return after reboot; console tail:" >&2
        tail -n 40 "$WORK/console.log" >&2
        echo "vm-test: waiting 5 more minutes in case shutdown is only slow" >&2
        wait_ssh && up=1
        [ "$up" -eq 1 ] || { echo "vm-test: still unreachable; console tail:" >&2; tail -n 25 "$WORK/console.log" >&2; }
    fi
    if [ "$up" -eq 1 ]; then
        timeout 600 "${AP[@]}" tests/vm/verify.yml -e after_reboot=true || rc=1
        timeout 900 "${AP[@]}" tests/vm/docker.yml -e after_reboot=true || rc=1
        timeout 900 "${AP[@]}" tests/vm/published_ports.yml || rc=1
    else
        rc=1
    fi
fi
[ "$rc" -eq 0 ] && echo "vm-test: $OS PASSED" || echo "vm-test: $OS FAILED"
exit "$rc"
