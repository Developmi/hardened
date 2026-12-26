#!/usr/bin/env bash
# Refusal paths of scripts/deploy-tag.sh, run against throwaway repositories.
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
export GIT_CONFIG_GLOBAL=/dev/null GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t

git init -q --bare "$tmp/o.git"
git init -q -b main "$tmp/w"; cd "$tmp/w"
git remote add origin "$tmp/o.git"
mkdir scripts; cp "$here/scripts/deploy-tag.sh" scripts/
printf "A=ENC[AES256_GCM,data:x]\nsops_mac=ENC[x]\n" > a.sops.env
printf "key: ENC[AES256_GCM,data:x]\nsops:\n  mac: ENC[x]\n" > b.sops.yml
git add -A; git -c commit.gpgsign=false commit -qm init; git push -q origin main

run() { echo "${1:-}" | bash scripts/deploy-tag.sh 2>&1 || true; }
expect() { grep -q "$1" <<<"$2" || { echo "FAIL: expected '$1' in: $2"; exit 1; }; }

echo x > dirty; expect "uncommitted" "$(run)"; rm dirty
echo "plain: 1" > e.sops.yml; git add -A; git -c commit.gpgsign=false commit -qm plain; git push -q origin main
expect "not encrypted" "$(run)"
git reset -q --hard HEAD~1; git push -qf origin main
# sops metadata with a decrypted value: only the MAC is ENC[, so it must be refused
printf "key: plain\nsops:\n  mac: ENC[x]\n" > c.sops.yml; git add -A; git -c commit.gpgsign=false commit -qm mac-only; git push -q origin main
expect "not encrypted" "$(run)"
git reset -q --hard HEAD~1; git push -qf origin main
# ENC[ values without sops metadata
printf "k: ENC[a]\nj: ENC[b]\n" > d.sops.yml; git add -A; git -c commit.gpgsign=false commit -qm no-meta; git push -q origin main
expect "not encrypted" "$(run)"
git reset -q --hard HEAD~1; git push -qf origin main
echo y > c; git add -A; git -c commit.gpgsign=false commit -qm local
expect "not the pushed" "$(run)"
git reset -q --hard origin/main
expect "not confirmed" "$(run no)"
git rev-parse -q --verify refs/tags/deploy >/dev/null && { echo "FAIL: tag created without confirmation"; exit 1; }
echo "ok"
