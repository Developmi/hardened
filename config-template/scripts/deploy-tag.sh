#!/usr/bin/env bash
# Sign and move the deploy tag that servers pull. Shows what changes first and
# never signs without an explicit typed confirmation.
set -euo pipefail

TAG="${DEPLOY_TAG:-deploy}"
REMOTE="${DEPLOY_REMOTE:-origin}"
BRANCH="${DEPLOY_BRANCH:-main}"

die() { echo "refused: $*" >&2; exit 1; }

cd "$(git rev-parse --show-toplevel)"

[ -z "$(git status --porcelain)" ] || die "uncommitted changes in the working tree"
git fetch -q "$REMOTE" "$BRANCH"
[ "$(git rev-parse HEAD)" = "$(git rev-parse "$REMOTE/$BRANCH")" ] \
    || die "HEAD is not the pushed $REMOTE/$BRANCH"

# Every SOPS file must be encrypted; a plaintext one must never be deployed.
# Heuristic: SOPS metadata (YAML/JSON "sops" block, or dotenv sops_mac=) plus at least two ENC[ tokens,
# because the MAC itself is one, so a second proves some value is encrypted. check-config is the full gate.
while IFS= read -r f; do
    case "$f" in *.example|.sops.yaml) continue ;; esac
    grep -qE '(^sops:|"sops":|^sops_mac=)' "$f" || die "$f is not encrypted"
    [ "$(grep -o 'ENC\[' "$f" | wc -l)" -ge 2 ] || die "$f is not encrypted"
done < <(git ls-files '*.sops.*')

old="$(git rev-parse -q --verify "refs/tags/$TAG^{commit}" || true)"
echo "Deploy tag '$TAG': ${old:-<none>} -> $(git rev-parse HEAD)"
if [ -n "$old" ]; then git log --stat --oneline "$old..HEAD"; else git log --stat --oneline -n 20; fi

printf "Type '%s' to sign and push the tag: " "$TAG"
read -r answer
[ "$answer" = "$TAG" ] || die "not confirmed"

git tag -sf "$TAG" -m "deploy $(git rev-parse --short HEAD)"
git push -f "$REMOTE" "refs/tags/$TAG"
