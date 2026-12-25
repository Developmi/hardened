#!/usr/bin/env bash
# vm-lab.sh - One persistent throwaway QEMU VM for rehearsals (deploy, backup/restore, reboot).
# Unlike vm-test.sh the VM stays up between commands, so a multi-step run can be driven by hand.
#
# Usage: scripts/vm-lab.sh up <os> | stop | start | ssh [cmd...] | scp <src> <dst> | reboot | status | down
# Limits: 2 GB RAM, 2 CPUs, one VM at a time, user-mode network (no bridge, no libvirt, no
# Tailscale), temporary SSH key, official checksummed cloud image kept outside the repository.
set -uo pipefail

STATE="$HOME/.cache/hardened-vm/lab"
PORT="${VM_SSH_PORT:-2222}"
WEB_PORT="${VM_WEB_PORT:-8080}"
DISK_GB="${VM_DISK_GB:-24}"
MEM_MB=2048
MIN_FREE_MB=3500
SSH_OPTS=(-i "$STATE/key" -p "$PORT" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null
    -o ConnectTimeout=5 -o IdentitiesOnly=yes -o LogLevel=ERROR)

running() { [ -f "$STATE/qemu.pid" ] && kill -0 "$(cat "$STATE/qemu.pid")" 2>/dev/null; }
wait_ssh() {
    for _ in $(seq 1 60); do ssh "${SSH_OPTS[@]}" automation@127.0.0.1 true 2>/dev/null && return 0; sleep 5; done
    return 1
}

launch() {
    timeout 14400 qemu-system-x86_64 -enable-kvm -cpu host -m "$MEM_MB" -smp 2 \
        -display none -serial "file:$STATE/console.log" -daemonize -pidfile "$STATE/qemu.pid" \
        -drive "file=$STATE/disk.qcow2,if=virtio" \
        -drive "file=$STATE/seed.iso,if=virtio,media=cdrom,readonly=on" \
        -netdev "user,id=n0,hostfwd=tcp:127.0.0.1:${PORT}-:22,hostfwd=tcp:127.0.0.1:${WEB_PORT}-:80" \
        -device virtio-net-pci,netdev=n0 || { echo "vm-lab: qemu failed to start" >&2; exit 4; }
}

case "${1:-}" in
up)
    OS="${2:?usage: vm-lab.sh up <debian13|ubuntu2404|ubuntu2604>}"
    IMAGE="$HOME/.cache/hardened-vm/$OS/$OS.img"
    [ -f "$IMAGE" ] || { echo "vm-lab: image not found: $IMAGE" >&2; exit 2; }
    running && { echo "vm-lab: a lab VM is already running" >&2; exit 3; }
    free_mb=$(awk '/MemAvailable/ {print int($2/1024)}' /proc/meminfo)
    [ "$free_mb" -ge "$MIN_FREE_MB" ] || { echo "vm-lab: only ${free_mb} MB available; not starting" >&2; exit 3; }
    rm -rf "$STATE"; mkdir -p "$STATE"
    ssh-keygen -q -t ed25519 -N '' -f "$STATE/key" -C vm-lab
    cat > "$STATE/user-data" <<UD
#cloud-config
users:
  - name: automation
    sudo: ALL=(ALL) NOPASSWD:ALL
    shell: /bin/bash
    ssh_authorized_keys:
      - $(cat "$STATE/key.pub")
ssh_pwauth: false
UD
    printf 'instance-id: vm-lab-%s\nlocal-hostname: vm-lab\n' "$OS" > "$STATE/meta-data"
    xorriso -as genisoimage -quiet -volid cidata -joliet -rock -output "$STATE/seed.iso" \
        "$STATE/user-data" "$STATE/meta-data" 2>/dev/null
    qemu-img create -q -f qcow2 -F qcow2 -b "$IMAGE" "$STATE/disk.qcow2" "${DISK_GB}G"
    launch
    if wait_ssh; then echo "vm-lab: $OS is up (ssh 127.0.0.1:$PORT, web 127.0.0.1:$WEB_PORT, state $STATE)"
    else echo "vm-lab: SSH never came up" >&2; exit 5; fi
    ;;
stop)
    running || { echo "vm-lab: not running"; exit 0; }
    ssh "${SSH_OPTS[@]}" automation@127.0.0.1 'sudo -n systemctl poweroff' || true
    for _ in $(seq 1 30); do running || break; sleep 2; done
    running && kill "$(cat "$STATE/qemu.pid")"
    echo "vm-lab: stopped, disk kept in $STATE"
    ;;
start)
    running && { echo "vm-lab: already running" >&2; exit 3; }
    [ -f "$STATE/disk.qcow2" ] || { echo "vm-lab: no lab disk to start" >&2; exit 2; }
    free_mb=$(awk '/MemAvailable/ {print int($2/1024)}' /proc/meminfo)
    [ "$free_mb" -ge "$MIN_FREE_MB" ] || { echo "vm-lab: only ${free_mb} MB available; not starting" >&2; exit 3; }
    launch
    if wait_ssh; then echo "vm-lab: started again"; else echo "vm-lab: SSH never came up" >&2; exit 5; fi
    ;;
ssh) shift; ssh "${SSH_OPTS[@]}" automation@127.0.0.1 -- "$*" ;;
scp) shift; scp -q -i "$STATE/key" -P "$PORT" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
        -o IdentitiesOnly=yes -o LogLevel=ERROR "$@" ;;
reboot)
    ssh "${SSH_OPTS[@]}" automation@127.0.0.1 'sudo -n systemctl reboot' || true
    sleep 20
    if wait_ssh; then echo "vm-lab: back after reboot"
    else echo "vm-lab: SSH did not return" >&2; tail -n 30 "$STATE/console.log" >&2; exit 1; fi
    ;;
status) running && echo "vm-lab: running (pid $(cat "$STATE/qemu.pid"))" || echo "vm-lab: not running" ;;
down)
    if running; then kill "$(cat "$STATE/qemu.pid")"; sleep 3; fi
    rm -rf "$STATE"; echo "vm-lab: removed"
    ;;
*) echo "usage: vm-lab.sh up <os> | stop | start | ssh [cmd] | scp <src> <dst> | reboot | status | down" >&2; exit 2 ;;
esac
