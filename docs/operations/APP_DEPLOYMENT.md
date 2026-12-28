---
title: Application deployment by pull (L5)
last_updated: 2026-12-26
owner: TBD
audience: operators
status: active
---

# Application deployment by pull

Servers pull their applications from a private repository, check its signature, and converge
them. Nobody logs in to deploy. hardened installs the machinery once (`make deploy-apps`);
after that a deploy is a signed change in the private repository.

The private repository holds data only: compose files pinned by image digest, SOPS-encrypted
environment files and one manifest per host. Its layout is `config-template/`
(`make config-init HARDENED_CONFIG=/path/to/private-repo`). The hardened code reaches the
servers as a git submodule pinned by that repository, so one verified commit fixes the data and
the code version together.

## What runs where

| Where                                                     | What                                                                                                                                                                           | Never                                              |
| --------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ | -------------------------------------------------- |
| Controller (`make deploy-apps`)                           | Installs `uv`, Python 3.14 and ansible-core (hash-pinned from `uv.lock`), `sops`, a trusted-keys keyring, a per-server age key and read-only deploy key, and the systemd timer | Firewall, SSH, users, Tailscale                    |
| Server (`hardened-apps-pull`, every `apps_pull_interval`) | `ansible-pull` of the private repository, signature check, then the `L5_apps` role per app                                                                                     | Anything outside `app_base_dir` and docker compose |

Per application the role asserts every image is `name@sha256:<digest>` (no `build`,
`privileged` or host networking), creates `app_base_dir/<app>/`, renders `.env` (0600) from the
host's SOPS file, logs in to the registry only for the `up`, runs `docker compose up -d --wait`
and logs out. An unchanged repository restarts nothing: a run reports `changed=0`.

## Trust: what the signature check proves

The server runs `git verify-commit` (or `verify-tag` when the ref is an annotated tag) with a
GnuPG home that holds only `apps_trusted_gpg_keys`. A commit or tag signed by any other key, or
unsigned, stops the run before anything executes; the running apps are not touched.

- **Tag mode (recommended).** `apps_repo_ref: deploy` and only your own key in the keyring. You
  deploy by pushing a signed annotated tag. GitHub is not in the trust path.
- **Branch mode.** `apps_repo_ref: main`, keyring = your key plus GitHub's web-flow key (a merge
  made in the GitHub UI is signed by GitHub, not by you). The signature then proves "GitHub made
  this commit", not who approved it. Safety depends on GitHub account security and branch
  protection (required review, no admin bypass, restricted pushers).
- Moving a ref to an older commit that is still validly signed is accepted. Restrict who can push
  tags or branches; a rollback is `git revert` and a new signed tag.
- `ansible-pull` has no fingerprint allowlist; the keyring is the allowlist, and bootstrap
  asserts the keyring holds exactly `apps_trusted_gpg_fingerprints`.

## Secrets

Each server generates its own age key on first bootstrap; the private half never leaves it. The
bootstrap prints the public recipient and a deploy key. Add the recipient to the private
repository's `.sops.yaml`, run `sops updatekeys` on the files that server must read, and register
the deploy key as read-only. A server with the wrong key fails at decryption and leaves the
running app alone.

An app can receive its secrets as files (`secrets_sops` in the manifest entry) instead of a `.env`:
one 0400 file per secret under `/srv/app/<app>/secrets`, read by the container at
`/run/secrets/<NAME>`. What this protects, the accepted risk and the steps after a suspected
compromise are in [SECRETS.md](../security/SECRETS.md).

## Failure, rollback, schedules

- A failed run exits non-zero, systemd runs `hardened-apps-failed.service` (`apps_alert_command`,
  journal by default) and the timer retries. Do not rely on `ansible-pull -o`: it would never
  retry a failed commit.
- Rollback: `git revert` the change, sign, push the tag. Converges in one run.
- A failed `up` can recreate a stack; keep databases in their own stack and snapshot before risky
  changes.
- Scheduled jobs belong in the application's compose file (a job container with its own loop).

## Edge

Routing stays in `ingress.yml` of the private configuration and is deployed with
`make deploy-edge`. Applications join `public_net` (external) so Caddy can reach them.
Opt-in per-site options: `allowed_paths`, `body_guard.exceptions`, `proxy_headers.read_timeout`
and `write_timeout`, `access_log.drop_client_ip` / `redact_uri`, and the host variable
`caddy_server_timeouts`. See `config-template/inventory/group_vars/all/ingress.yml.example`.

Set `apps_pull_timer_enabled: false` to install the pull units without starting the timer
(for example until the deploy key is registered); `make deploy-apps CHECK=1` is a dry run.

`access_log.drop_client_ip` removes the client address from the access log, so CrowdSec
cannot ban clients of that site. Use it only where that trade-off is acceptable.

URLs that carry a secret (emailed confirm or unsubscribe links) need three settings together:
`access_log.redact_uri` hides the secret in the access log, `access_log.drop_headers: [Referer]`
drops the header that could repeat it, and `waf_no_audit_paths` (a service option, or the host
variable `caddy_waf_no_audit_paths`) lists the path prefixes the WAF must not audit. Those requests
are still inspected and blocked. Because the WAF prints the URL in its own log lines, which cannot be
filtered, the runtime log leaves the WAF logger out whenever any such path is set; the audit log of
every other route keeps the client address and the request line. Request bodies are never audited.

## Tested

Disposable Debian 13 VM with the pinned Docker: first deploy, unchanged run (no restart),
non-existent digest, tag instead of digest, revert, unsigned commit, commit signed by an unknown
key, secret encrypted for another age key, signed moving tag, tag on an unsigned commit, reboot.
