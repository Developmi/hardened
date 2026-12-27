---
title: Application secrets, accepted risk and response
last_updated: 2026-12-26
owner: TBD
audience: operators
status: active
---

# Application secrets

How the L5 apps role delivers secrets, what that protects, what it does not, and what to do when
a server may be compromised. The deployment flow is in
[APP_DEPLOYMENT.md](../operations/APP_DEPLOYMENT.md#secrets).

## How a secret reaches a container

1. The secret lives in git only as SOPS ciphertext, encrypted for the operators and for each
   server that must read it. `config-template/scripts/seed-secrets.sh` creates and rotates it.
2. On the server, the pull run decrypts it with that server's age key (`/etc/hardened-apps/age.key`,
   mode 0400) and writes **one file per secret** under `/srv/app/<app>/secrets` (directory 0700,
   files 0400), owned by the user the container runs as, shifted by the user-namespace remap.
3. Compose mounts them as file secrets at `/run/secrets/<NAME>`. A container sees only the files
   its service lists, and the values are not in its environment or in `docker inspect`.

When a secret file changes, the pull run recreates the services that mount it (a running
container keeps the old file otherwise). A service that depends on a one-shot job, such as a
migration, sees that job started again on every pull run, so write one-shot commands to be
idempotent.

Apps not yet moved still use `env_sops`, which renders a 0600 `.env`. Both paths coexist.

## What is protected

- Git, forks and CI logs hold only ciphertext. The volumes backup excludes `/etc/hardened-apps`
  (age key, deploy key), and the 0400 files under `/srv/app` are outside its default paths.
- A compromised container reads only its own secret files, not those of its neighbours.
- Swap is switched off by the L1 baseline, so a decrypted value is not paged to disk. hardened
  does not configure core dumps: if you keep them, restrict them yourself.
- Ansible's temporary files (which can briefly hold a value) and the registry credentials live on
  tmpfs for the length of a run.
- Only a signed deploy tag changes what a server converges to.

## Accepted risk

Root on the host can read the age key and the decrypted files. The values must exist in clear for
the app to use them, and a vault or a KMS would move that problem rather than remove it, at a
cost this project does not justify today. The mitigation is to keep the blast radius small:

- one age key per server, so a lost key exposes only what that server could open;
- least-privilege provider tokens (registry read-only, object storage limited to one bucket,
  one key per purpose);
- secrets that cannot be rotated without a migration (hash salts, signing and data-encryption
  keys, a database password that is read only at first initialisation) are marked `immutable`.

## If a server may be compromised

Old ciphertext stays in git history, so a revoked key is not enough: every secret that server
could open must be replaced, not only re-encrypted.

1. Cut access: firewall or overlay-network ACL, and stop the pull timer.
2. Keep a snapshot of the disk for analysis.
3. Replace the server's age key and recipient first, so nothing new is encrypted for it.
4. Revoke the provider tokens it held (registry, object storage, email, captcha, DNS).
5. Rotate the app secrets with `seed-secrets.sh HOST APP --replace NAME`. Session and signing
   keys log users out; database and cache passwords need a coordinated restart; derived values
   such as connection URLs are rebuilt.
6. Rotate the deploy key, and the operator key last, only if the controller is suspect.
7. Rebuild the server from the repository.
