# Private configuration

Data for a hardened deployment: inventory, per-host variables, the ingress catalogue,
SOPS-encrypted secrets and application folders. No code lives here; the Ansible code
stays in the public hardened repository.

Create it with `make config-init HARDENED_CONFIG=/path/to/private-repo` (run in hardened),
then copy each `*.example` file to its real name and edit it
(`inventory/hosts.ini.example`, `inventory/group_vars/all/ingress.yml.example`,
`inventory/group_vars/all/secrets.sops.yml.example`, `hosts/example-host.yml.example`).
This folder is the single source of every example; the public `inventory/` holds none.

## Layout

- `inventory/hosts.ini`, `inventory/host_vars/<host>.yml`: hosts and per-host settings.
- `inventory/group_vars/all/ingress.yml`: routing catalogue (domains, upstreams, profiles).
- `inventory/group_vars/all/secrets.sops.yml`: encrypted secrets (SOPS + age).
- `.sops.yaml`: SOPS rules and recipients (public keys only; add each server's age recipient).
- `hosts/<hostname>.yml`, `apps/<app>/`: applications each server pulls and converges
  (compose files pinned by image digest, secrets encrypted per server).
- `apps/<host>/<app>/secrets.spec`: the names of an app's secrets (never values); `scripts/seed-secrets.sh <host> <app>` creates or completes the encrypted files from it, asks only for what is missing and never prints a value. `--check` lists what is missing, `--replace NAME` rotates one secret. See `apps/example-app/secrets.spec.example`.
- `local.yml`, `ansible.cfg`: the playbook `ansible-pull` runs on the servers.
- `hardened/`: the hardened repository as a git submodule, pinned to a released tag.

## Use it

    make deploy-hardening HARDENED_CONFIG=/path/to/private-repo TARGET=<host>
    make check-config HARDENED_CONFIG=/path/to/private-repo

Export `HARDENED_CONFIG` once in your shell to avoid repeating it.

## Rules

- Encrypt every `*.sops.*` file before committing; `make check-config` refuses it otherwise.
- Never commit private keys, age identities, vault password files or decrypted copies.
- Sign commits (and the deploy tag when servers follow a tag).
- Move the deploy tag with `scripts/deploy-tag.sh` (tests: `tests/test-deploy-tag.sh`).
