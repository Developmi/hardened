#!/usr/bin/env bash
# Self-test: the code and the defaults name no specific server. Hosts are data and live in the private
# inventory; tracked code speaks of host classes (brain, muscle) and of the inventory hostname.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
hits="$(git -C "$ROOT" grep -nE '\b(brain|muscle|scratch)-[0-9]+\b' -- inventory roles playbooks apps _shared)"
if [ -n "$hits" ]; then
    echo "FAIL: a specific host is named in tracked code or defaults (use a host class or {{ inventory_hostname }}):"
    echo "$hits"
    exit 1
fi
echo "ok: no specific host is named in inventory, roles, playbooks or apps"
nuke="$(git -C "$ROOT" grep -n 'nuke_protected_hosts:' -- playbooks/ops/nuke_guard.yml | head -1)"
case "$nuke" in
    *"[]"*) echo "ok: the nuke guard has no built-in protected hosts" ;;
    *) echo "FAIL: the nuke guard must start with an empty protected list (hosts are protected in the inventory)"; exit 1 ;;
esac
# Removed feature: Portainer is not part of the suite (container visibility comes from the observability stack).
pt="$(git -C "$ROOT" grep -il 'portainer' -- inventory roles playbooks apps _shared Makefile scripts .github config-template .ansible-lint .gitignore molecule tests ':!tests/no-real-hosts/run.sh')"
if [ -n "$pt" ]; then
    echo "FAIL: Portainer was removed but is still referenced:"
    echo "$pt"
    exit 1
fi
echo "ok: no Portainer reference in code, inventory, apps or CI"
