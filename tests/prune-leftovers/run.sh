#!/usr/bin/env bash
# Self-test for `make prune-leftovers`: stand-ins for docker and apt-get record every call, so the test
# proves what the playbook removes, what it refuses to remove, and that a check-mode run removes nothing.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
fail=0
check() { local d="$1"; shift; if "$@"; then echo "ok: $d"; else echo "FAIL: $d"; fail=1; fi; }
play() { (cd "$ROOT" && PATH="$WORK/bin:$PATH" ANSIBLE_CONFIG="$ROOT/ansible.cfg" "$ROOT/tools/bin/uv" run --locked ansible-playbook -i "$WORK/inv.ini" playbooks/ops/prune-leftovers.yml --limit host-x -e ansible_become=false "$@"); }

H64="$(printf 'a%.0s' {1..64})"
mkdir -p "$WORK/bin" "$WORK/state" "$WORK/junk/old"
printf '[all]\nhost-x ansible_connection=local ansible_python_interpreter=/usr/bin/python3\n' >"$WORK/inv.ini"
printf 'img111111111\nimg222222222\nimgbusy00000\n' >"$WORK/state/dangling"
# A container started from an image pinned by digest runs from a "dangling" image: it is listed by its full id.
echo "sha256:imgbusy00000$(printf '0%.0s' {1..52})" >"$WORK/state/container_images"
echo cont1 >"$WORK/state/containers"
printf '%s\nkeepme\n' "$H64" >"$WORK/state/vols"
printf 'old-image:1\n' >"$WORK/state/images"
printf 'busy-image:1\n' >>"$WORK/state/images"
echo c1 >"$WORK/state/users_busy-image:1"
printf 'oldvol\nbusyvol\n' >"$WORK/state/namedvols"
echo c2 >"$WORK/state/volusers_busyvol"

cat >"$WORK/bin/docker" <<STUB
#!/bin/sh
S="$WORK/state"; echo "\$*" >>"$WORK/docker.log"
case "\$1 \$2" in
  "ps -a") case "\$*" in *ancestor=*) cat "\$S/users_\${4#ancestor=}" 2>/dev/null;; *volume=*) cat "\$S/volusers_\${4#volume=}" 2>/dev/null;; *) cat "\$S/containers";; esac;;
  "image ls") case "\$*" in *dangling=true*) cat "\$S/dangling";; *) grep -x "\$4" "\$S/images";; esac;;
  "inspect --format") cat "\$S/container_images";;
  "volume ls") cat "\$S/vols";;
  "volume inspect") grep -x "\$3" "\$S/namedvols" >/dev/null && echo "\$3";;
esac
exit 0
STUB
cat >"$WORK/bin/apt-get" <<STUB
#!/bin/sh
echo "apt-get \$*" >>"$WORK/docker.log"
case "\$*" in *-s*) printf 'Purg linux-headers-6.1.0-old [6.1.0]\nPurg vim-tiny [1.0]\nPurg linux-image-6.1.0-old [6.1.0]\n';; esac
exit 0
STUB
chmod +x "$WORK/bin/docker" "$WORK/bin/apt-get"

# 1. A check-mode run removes nothing.
: >"$WORK/docker.log"
play --check -e '{"prune_images":["old-image:1"],"prune_volumes":["oldvol"],"prune_old_kernel_packages":true}' >"$WORK/out1" 2>&1
check "check mode removes nothing" bash -c "! grep -Eq '^(image rm|volume rm|apt-get purge)' '$WORK/docker.log'"
check "check mode lists what would go" grep -q 'old-image:1' "$WORK/out1"

# 2. A real run removes the dangling images, only anonymous volumes, and the named items nothing uses.
: >"$WORK/docker.log"
play -e '{"prune_images":["old-image:1"],"prune_volumes":["oldvol"],"prune_old_kernel_packages":true}' >"$WORK/out2" 2>&1
check "real run succeeds" grep -q 'failed=0' "$WORK/out2"
check "dangling images are removed" grep -q '^image rm img111111111' "$WORK/docker.log"
check "a dangling image a container still uses is kept" bash -c "! grep -q '^image rm imgbusy00000' '$WORK/docker.log'"
check "an anonymous volume is removed" grep -q "^volume rm $H64" "$WORK/docker.log"
check "a named unused volume is kept by the anonymous sweep" bash -c "! grep -q '^volume rm keepme' '$WORK/docker.log'"
check "a listed image is removed" grep -q '^image rm old-image:1' "$WORK/docker.log"
check "a listed volume is removed" grep -q '^volume rm oldvol' "$WORK/docker.log"
check "old kernel packages are purged" grep -Eq '^apt-get purge.*linux-image-6.1.0-old' "$WORK/docker.log"
check "other packages are left alone" bash -c "! grep -Eq '^apt-get purge.*vim-tiny' '$WORK/docker.log'"

# 3. An image or a volume that a container still uses is refused, and nothing else of the list is touched first.
: >"$WORK/docker.log"
play -e '{"prune_images":["busy-image:1"],"prune_dangling_images":false,"prune_anonymous_volumes":false}' >"$WORK/out3" 2>&1
check "an image in use is refused" bash -c "! grep -q 'failed=0' '$WORK/out3'"
check "an image in use is not removed" bash -c "! grep -q '^image rm busy-image' '$WORK/docker.log'"
: >"$WORK/docker.log"
play -e '{"prune_volumes":["busyvol"],"prune_dangling_images":false,"prune_anonymous_volumes":false}' >"$WORK/out4" 2>&1
check "a volume in use is refused" bash -c "! grep -q 'failed=0' '$WORK/out4'"
check "a volume in use is not removed" bash -c "! grep -q '^volume rm busyvol' '$WORK/docker.log'"

# 4. Files: removed when listed, and a protected path is refused.
play -e "{\"prune_files\":[\"$WORK/junk/old\"],\"prune_dangling_images\":false,\"prune_anonymous_volumes\":false}" >/dev/null 2>&1
check "a listed path is removed" test ! -e "$WORK/junk/old"
# The refusal is checked in check mode, so a guard that fails can never remove a real path.
for bad in /srv / // /srv/ /srv/. /srv/../etc relative/dir; do
    play --check -e "{\"prune_files\":[\"$bad\"],\"prune_dangling_images\":false,\"prune_anonymous_volumes\":false}" >"$WORK/out5" 2>&1
    check "a protected or unclear path is refused: $bad" bash -c "! grep -q 'failed=0' '$WORK/out5'"
done
exit "$fail"
