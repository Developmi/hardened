#!/usr/bin/env bash
# Every deploy-* target must pass "--check --diff" to each ansible-playbook call
# when CHECK=1 is set, and must never add it otherwise.
set -u
fail=0
while read -r t; do
    on="$(make -n "$t" CHECK=1 HARDENED_CONFIG= 2>/dev/null | grep 'ansible-playbook' || true)"
    off="$(make -n "$t" HARDENED_CONFIG= 2>/dev/null | grep 'ansible-playbook' || true)"
    if [ -n "$on" ] && printf '%s\n' "$on" | grep -qv -- '--check --diff'; then
        echo "self-test: $t ignores CHECK=1"; fail=1
    fi
    if [ -n "$off" ] && printf '%s\n' "$off" | grep -q -- '--check'; then
        echo "self-test: $t adds --check by default"; fail=1
    fi
done < <(grep -oE '^deploy-[a-z-]+' Makefile | sort -u)
exit "$fail"
