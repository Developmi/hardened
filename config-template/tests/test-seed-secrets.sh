#!/usr/bin/env bash
# scripts/seed-secrets.sh against a disposable repository, throwaway age keys and fake values.
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
export GIT_CONFIG_GLOBAL=/dev/null
SOPS="${SOPS:-$(command -v sops)}"; export SOPS
AGE_KEYGEN="${AGE_KEYGEN:-$(command -v age-keygen)}"
"$AGE_KEYGEN" -o "$tmp/op.key" 2>/dev/null; "$AGE_KEYGEN" -o "$tmp/srv.key" 2>/dev/null
op="$("$AGE_KEYGEN" -y "$tmp/op.key")"; srv="$("$AGE_KEYGEN" -y "$tmp/srv.key")"
git init -q "$tmp/r"; cd "$tmp/r"; mkdir scripts bin; cp "$here/scripts/seed-secrets.sh" scripts/
cat > .sops.yaml <<Y
creation_rules:
  - path_regex: apps/h1/.*\.sops\.(env|ya?ml|json)$
    age: $op,$srv
  - path_regex: apps/h2/.*\.sops\.(env|ya?ml|json)$
    age: $op
Y
export SOPS_AGE_KEY_FILE="$tmp/op.key"
# A stand-in for docker records its arguments and prints a fixed bcrypt-looking hash.
cat > bin/docker <<'D'
#!/usr/bin/env bash
echo "$*" >> "$STUB_LOG"; cat > /dev/null; echo '$2b$12$abcdefghijklmnopqrstuuABCDEFGHIJKLMNOPQRSTUVWXYZ01234'
D
chmod +x bin/docker; export STUB_LOG="$tmp/docker.log" PATH="$PWD/bin:$PATH"
IMG='ghcr.io/o/app@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'

mkdir -p apps/h1/app apps/h2/app
cat > apps/h1/app/secrets.spec <<S
file secrets.sops.env
SALT       generate=hex32  immutable
JWT        generate=hex32  # an inline comment is ignored
API_KEY    ask   # Key issued by the API provider
ADMIN_HASH hash=bcrypt image=$IMG quote=single
PG_PASS    generate=hex32
DB_URL     derive=postgres://app:{PG_PASS}@db/x
CONF       derive=requirepass {PG_PASS}
file registry.sops.yaml
username   plain  # Registry user that can pull the image
token      ask
S
cp apps/h1/app/secrets.spec apps/h2/app/secrets.spec

fail() { echo "FAIL: $*"; [ -z "${DEBUG:-}" ] || { ls -R apps; "$SOPS" decrypt apps/h1/app/secrets.sops.env | cut -c1-30; }; exit 1; }
seed() { bash scripts/seed-secrets.sh "$@" 2>&1; }
dec() { SOPS_AGE_KEY_FILE="$tmp/${3:-op}.key" "$SOPS" decrypt "$1" | grep -E "^$2[=:]" | head -1; }

# 1. First run asks only for what cannot be generated, in spec order, and prints no value.
out="$(printf 'fake-api\nfake-admin-pass\nghuser\nfake-token\n' | seed h1 app)" || fail "first run: $out"
# shellcheck disable=SC2016
echo "$out" | grep -qE 'fake-|ghuser|[0-9a-f]{64}|\$2b\$' && fail "a value was printed"
echo "$out" | grep -q "2 age recipients" || fail "recipient count not reported"
echo "$out" | grep -q 'API_KEY: Key issued by the API provider' || fail "the spec description is not shown before the prompt"
echo "$out" | grep -q 'username: Registry user that can pull the image' || fail "the spec description is not shown for a plain value"
echo "$out" | grep -A1 'saved: apps/h1/app/registry.sops.yaml' | grep -q 'names: username token *$' || fail "saved line must list only the names of its own file"
f=apps/h1/app
for k in op srv; do
  dec $f/secrets.sops.env SALT "$k" | grep -qE '^SALT=[0-9a-f]{64}$' || fail "salt ($k)"
  dec $f/secrets.sops.env API_KEY "$k" | grep -qx 'API_KEY=fake-api' || fail "api key ($k)"
  dec $f/secrets.sops.env ADMIN_HASH "$k" | grep -qE "^ADMIN_HASH='\\\$2b\\\$12\\\$" || fail "single-quoted hash ($k)"
  dec $f/registry.sops.yaml token "$k" | grep -qx 'token: fake-token' || fail "registry token ($k)"
done
grep -rq 'fake-admin-pass' . --exclude-dir=.git && fail "password on disk"
grep -q 'fake-admin-pass' "$STUB_LOG" && fail "password passed as an argument"
grep -q -- '--network none' "$STUB_LOG" || fail "hash container must have no network"
! compgen -G "$f/*.tmp" >/dev/null || fail "temp file left"

pg="$(dec $f/secrets.sops.env PG_PASS | cut -d= -f2)"
dec $f/secrets.sops.env DB_URL | grep -qx "DB_URL=postgres://app:$pg@db/x" || fail "derived value does not match its source"
dec $f/secrets.sops.env CONF | grep -qx "CONF=requirepass $pg" || fail "a derive template with a space is not kept whole"

# 2. Running again changes nothing and asks nothing.
before="$(sha256sum $f/*.sops.*)"
out="$(seed h1 app </dev/null)" || fail "rerun: $out"
[ "$before" = "$(sha256sum $f/*.sops.*)" ] || fail "rerun changed a file"

# 3. A new secret in the spec: only that one is asked, the others keep their value.
salt="$(dec $f/secrets.sops.env SALT)"; jwt="$(dec $f/secrets.sops.env JWT)"
awk '/^file registry/{print "NEW_KEY ask"} {print}' $f/secrets.spec > $f/s && mv $f/s $f/secrets.spec
out="$(printf 'fake-new\n' | seed h1 app)" || fail "new secret: $out"
[ "$salt" = "$(dec $f/secrets.sops.env SALT)" ] || fail "salt changed"
[ "$jwt" = "$(dec $f/secrets.sops.env JWT)" ] || fail "jwt changed"
dec $f/secrets.sops.env NEW_KEY | grep -qx 'NEW_KEY=fake-new' || fail "new secret missing"

# 4. --check lists what is missing and never prompts.
awk '/^file registry/{print "LATER ask"} {print}' $f/secrets.spec > $f/s && mv $f/s $f/secrets.spec
out="$(seed h1 app --check </dev/null)" && fail "--check must fail when a secret is missing"
echo "$out" | grep -q "LATER" || fail "--check did not name the missing secret"

# 5. --replace changes one named secret; the immutable one needs an explicit extra flag.
printf 'fake-later\n' | seed h1 app >/dev/null || fail "fill LATER"
jwt="$(dec $f/secrets.sops.env JWT)"
printf 'rotated-api\n' | seed h1 app --replace API_KEY >/dev/null || fail "replace"
dec $f/secrets.sops.env API_KEY | grep -qx 'API_KEY=rotated-api' || fail "replace did not write"
[ "$jwt" = "$(dec $f/secrets.sops.env JWT)" ] || fail "replace touched another secret"
out="$(seed h1 app --replace SALT </dev/null)" && fail "immutable replaced without the flag"
echo "$out" | grep -q immutable || fail "no immutable message"
[ "$salt" = "$(dec $f/secrets.sops.env SALT)" ] || fail "immutable changed"
seed h1 app --replace SALT --rotate-immutable </dev/null >/dev/null || fail "explicit immutable rotation refused"
[ "$salt" != "$(dec $f/secrets.sops.env SALT)" ] || fail "immutable not rotated"

# 5b. Replacing a source rebuilds what is derived from it, and only that.
printf 'x\n' >/dev/null; seed h1 app --replace PG_PASS </dev/null >/dev/null || fail "replace PG_PASS"
pg2="$(dec $f/secrets.sops.env PG_PASS | cut -d= -f2)"
[ "$pg" != "$pg2" ] || fail "PG_PASS not replaced"
dec $f/secrets.sops.env DB_URL | grep -qx "DB_URL=postgres://app:$pg2@db/x" || fail "derived value not rebuilt"

# 6. Refusals leave nothing behind.
printf '"1"' | "$SOPS" set --value-stdin "$f/secrets.sops.env" '["EXTRA"]'
out="$(seed h1 app </dev/null)" && fail "undeclared secret accepted"
echo "$out" | grep -q EXTRA || fail "undeclared name not reported"
out="$(printf 'a\nb\nc\nd\n' | seed h2 app)" && fail "host with one recipient accepted"
echo "$out" | grep -qi recipient || fail "recipient message"
! compgen -G "apps/h2/app/*.sops.*" >/dev/null || fail "file written for a host without a server recipient"
out="$(seed h3 app </dev/null)" && fail "missing spec accepted"
mkdir -p apps/h1/bad; printf 'file x.sops.env\nA ask\n' > apps/h1/bad/secrets.spec
out="$(printf 'has"quote\n' | seed h1 bad)" && fail "quote accepted"
out="$(printf '\n' | seed h1 bad)" && fail "empty value accepted"
! compgen -G "apps/h1/bad/*.sops.*" >/dev/null || fail "partial file left"
echo ok
