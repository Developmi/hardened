#!/usr/bin/env bash
# check-docker-pool.sh - The Docker address pool must be private (RFC 1918
# 172.16.0.0/12): the L2 nftables rules that let containers reach the host
# (ICMP, docker_to_host_tcp_ports, exporter scraping) match 172.16.0.0/12 only.
# Usage: check-docker-pool.sh <vars-file>... (reads docker_address_pool_base)
set -uo pipefail

to_int() { local IFS=.; read -r a b c d <<<"$1"; echo $(( (a << 24) | (b << 16) | (c << 8) | d )); }

rc=0
for f in "$@"; do
    base=$(sed -n 's/^docker_address_pool_base:[[:space:]]*"\{0,1\}\([0-9./]*\)"\{0,1\}[[:space:]]*\(#.*\)\{0,1\}$/\1/p' "$f")
    if [[ ! $base =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2}$ ]]; then
        echo "$f: docker_address_pool_base missing or not a CIDR" >&2; rc=1; continue
    fi
    ip=${base%/*}; len=${base#*/}
    lo=$(to_int 172.16.0.0); hi=$(to_int 172.31.255.255); n=$(to_int "$ip")
    if (( len < 12 || len > 24 || n < lo || n > hi || (n | ((1 << (32 - len)) - 1)) > hi )); then
        echo "$f: docker_address_pool_base $base is outside 172.16.0.0/12 (nftables docker rules would not match it)" >&2; rc=1
    fi
done
exit "$rc"
