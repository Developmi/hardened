---
title: ADR-10 - Extension Point for Engine-Specific Firewall Rules
type: architecture
owner: maintainers
audience: all
version: v8.1.0
last-reviewed: 2026-12-13
status: accepted
principles: 8 (Boundaries), 10 (Reversibility)
project: developmi-hardened
repo: github.com/Developmi/hardened
---

## 1. Context

`roles/L2_compliance/general/tasks/security/nftables_rules.yml` enforces a `table inet filter` with `chain input { policy drop; }`. Previously, `allowed_ports` only opened TCP ports from any source (`0.0.0.0/0`), which prevents Kubernetes/k3s control-plane ports (`6443/tcp`, `10250/tcp`), CNI UDP tunnels (`51820/udp`, `8472/udp`), and pod-to-host traffic (`10.42.0.0/16`) from being scoped to private or admin CIDRs without bypassing the role's firewall.

Adding a separate nftables table cannot override a `drop` in another base chain on the same Netfilter hook.

---

## 2. Decision

Add an explicit, backward-compatible extension list `nftables_extra_input_rules: []` in `roles/L2_compliance/defaults/main.yml` and render each entry inside `chain input` in `nftables_rules.yml` immediately after `# Whitelisted ports` and before the `2019/2020` admin port `drop`.

- When `nftables_extra_input_rules` is empty (default), the rendered `/etc/nftables.conf` is byte-for-byte identical to `v8.0.0`.
- All rules pass `nft -c -f /etc/nftables.conf` validation before being applied.

---

## 3. Consequences

### Positive

- External consumers (such as k3s labs in `Developmi/platform-labs`) can scope TCP/UDP and CIDR rules inside `hardened`'s firewall without forking or disabling `L2_compliance`.
- Zero behavioral or output change for existing `v8.0.0` deployments.

### Negative

- Callers are responsible for valid nftables rule syntax in `nftables_extra_input_rules` (caught pre-apply by `nft -c -f`).
