#!/usr/bin/env bash
# Self-test for the platform version: it has one definition, it is read from the release version in
# pyproject.toml, and the release metadata (changelog, lock file) agrees with it.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
fail=0
check() { local d="$1"; shift; if "$@"; then echo "ok: $d"; else echo "FAIL: $d"; fail=1; fi; }

release="$(sed -n 's/^version = "\(.*\)"/\1/p' "$ROOT/pyproject.toml" | head -1)"
check "pyproject.toml carries a release version" test -n "$release"
check "the changelog tops with the release version" grep -qm1 "^## \[$release\]" "$ROOT/CHANGELOG.md"
check "the lock file carries the release version" grep -q "^version = \"$release\"" <(grep -A1 '^name = "developmi-hardened"' "$ROOT/uv.lock")

defs="$(git -C "$ROOT" grep -nE '^\s*platform_version:' -- . ':!tests' | wc -l)"
check "platform_version is defined exactly once" test "$defs" -eq 1
check "no template falls back to a hard-coded version" bash -c "! git -C '$ROOT' grep -nE \"platform_version \\| default\" -- . ':!tests' | grep -q ."

shown="$(cd "$ROOT" && tools/bin/uv run --locked ansible localhost -m debug -a 'var=platform_version' \
    -e "@roles/L1_os_baseline/defaults/main.yml" -e "role_path=$ROOT/roles/L1_os_baseline" 2>/dev/null | sed -n 's/.*"platform_version": "\(.*\)".*/\1/p')"
check "platform_version is v<release> ($shown)" test "$shown" = "v$release"
exit "$fail"
