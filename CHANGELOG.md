---
title: Changelog
last_updated: 2027-01-02
owner: TBD
audience: all
status: active
---

# Changelog

## [9.11.0] - 2027-01-02

### Security

- On sites with `proxy_headers.websocket`, any request carrying `Connection: Upgrade` and `Upgrade: websocket`, a POST included, skipped the WAF. The bypass is removed: Coraza handles upgrades, so the handshake is inspected like any request. The `websocket` key no longer changes the render.
- Sites with `websocket` or `allowed_paths` skipped `vpn_only`, the sensitive path block and UI IP rules, because Caddy runs `handle` before `abort` and `respond`. The order is now set globally. **Check your catalog for sites with those options and redeploy the edge.**
- The admin API (UI enabled) listened on every interface, so any container on the shared network could replace the edge configuration. It now listens only on `caddy-admin-net` (alias `caddy-control`). Metrics moved to port `2021`.
- A client could choose its own address for IP rules and rate limits by sending `X-Forwarded-For` through a proxy that appends to it. `trusted_proxies_strict` is now set.
- Requests refused by the WAF, the rate limiter or a dead upstream now carry HSTS, `nosniff` and frame options.

### Added

- Optional CrowdSec bouncer inside Caddy (`caddy_crowdsec_enabled`, off by default), with its own key from SOPS, a relay to the local API on the private Docker network, a check timer that alerts when bans stop arriving, and trusted addresses that are never refused. The default edge image carries the module.
- Daily check that reports stale restic locks. It never removes one.
- `ui_managed` sites: websocket upgrades and `waf_no_audit_paths` behave as on the other sites. `waf_mode` and `waf_extra_directives` are now refused on them instead of being silently ignored.

### Fixed

- Backup units have a time limit, alert when they hit it and leave no process or lock behind.
- A second deploy and check mode report no change on the edge; duplicate Docker and Tailscale apt entries are removed; the login banner shows the deployed version.
- `caddy reload` from the role failed with 403 when the admin API was enabled, and reported a change even when the configuration was the same.

### Changed

- Default edge image is caddy-waf `v3.11.0`, which adds the CrowdSec module (off until enabled). Redeploying the edge recreates the container.
- Default caddy-waf-ui image is `v1.5.0`. Saved exclusions now reach the running WAF, IP rules it writes match the visitor behind a proxy, and the WAF files it writes keep request bodies out of the audit log.

### Upgrade Notes

1. A site with `ui_managed: true` and `waf_mode` or `waf_extra_directives` now stops the deploy: remove those keys. Its first WAF overlay follows `waf_mode_default`.
2. `make deploy-hardening TARGET=<host>` (apt entries, banner, firewall).
3. `make deploy-edge BACKEND=caddy TARGET=<host>` (guards, headers, admin API).
4. `make deploy-monitoring TARGET=<host>` (metrics are scraped on port `2021`).
5. `make deploy-backups TARGET=<host>` (time limits, stale lock check).
6. Nodes that already ran the UI: files it wrote keep working as they were until that setting is saved again, and the deploy names them. Before redeploying, look at `/srv/app/ingress/ui-managed/`:
   - `ip-rules-*.conf` with `remote_ip`: these match the proxy, not the visitor. On sites with `websocket` or `allowed_paths` they did not run until now, so an old allowlist (`not remote_ip`) behind a proxy would refuse everyone: remove it first. Then save the IP rules again.
   - `waf-*.conf` with `SecAuditLogParts ABCDEFGHIJKZ`: request bodies still reach the audit log until the WAF mode of that site is saved again.
   - `exclusions-*.conf`: review them all. Rules saved earlier that never reached the running WAF load when Caddy is recreated; parameter exclusions take effect after one exclusion of that site is added or removed.
7. Sessions end after 15 minutes idle. The first allowlist entry through the API needs `"confirm_allowlist": true`.

## [9.10.4] - 2027-01-01

### Fixed

- CrowdSec: adopt the Caddy access log path (`crowdsec_caddy_access_log_path`, single source of truth shared with `caddy_acquis.yaml.j2`) when deduplicating legacy `acquis.yaml` and `acquis.d/setup.*.yaml` files so `/srv/app/ingress/caddy-data/logs/access.log` is acquired exactly once.

## [9.10.3] - 2027-01-01

### Fixed

- CrowdSec role now cleanly adopts an existing installation without duplicate APT repositories or duplicate log readers:
  - Removes legacy `/etc/apt/sources.list.d/crowdsec.list` only when `/etc/apt/sources.list.d/crowdsec.sources` is present, preventing `apt-get update` duplicate-source warnings.
  - Cleans duplicate `/var/log/auth.log` and `/var/log/syslog` entries from installer-created files (`/etc/crowdsec/acquis.yaml`, `/etc/crowdsec/acquis.d/setup.linux.yaml`, `/etc/crowdsec/acquis.d/setup.sshd.yaml`): files wholly covered by hardened are retired (`acquis.yaml` is left empty with a comment so `config.yaml` references remain valid; `setup.*.yaml` files are removed), while any additional source (for example `/var/log/kern.log`) is kept in place without duplicating the covered logs.
  - Never touches `/etc/crowdsec/acquis.d/setup.auditd.yaml` or custom user files in `/etc/crowdsec/acquis.d/`.
- `molecule/crowdsec` now recreates the legacy `crowdsec.list`, `acquis.yaml`, `setup.linux.yaml` (with `kern.log`), `setup.sshd.yaml`, and `setup.auditd.yaml` layout and verifies with real CrowdSec that `apt-get update` has no duplicate warning, each active log appears once, a test line in `auth.log` is read exactly once, `setup.auditd.yaml` is unchanged, `crowdsec` stays active after restart, and a second run reports `changed=0`.

## [9.10.2] - 2027-01-01

### Fixed

- Selective `--tags` runs of `playbooks/l2/hardening.yml` (`crowdsec`, `si-4`, `security`, `user_hardening`, `compliance`, `nist`) no longer silently skip the `L2_compliance` role and exit green. Previously the `include_role` carried only `[l2-compliance, tailscale]`. `apply: tags: [l2-compliance]` is unchanged, so each tag still executes only its own tasks.
- `roles/L2_compliance/tasks/main.yml` now includes the `crowdsec` tag on the CrowdSec (`si-4`) dispatch include.
- `SI-4 | Refresh apt cache` in `roles/L2_compliance/nist_800_53/si-4/tasks/agent.yml` now carries `[crowdsec, l2-compliance, nist, si-4]`, so it is no longer skipped on selective runs.

### Changed

- `molecule/crowdsec` now imports and runs the real `playbooks/l2/hardening.yml` with `--tags crowdsec` (leaving `security`, `user_hardening`, and `tailscale` enabled at their defaults) and verifies both that CrowdSec moves from `8080` to `8088` and that no SSH, firewall, user, Tailscale, or ACL task runs.

## [9.10.1] - 2027-01-01

### Fixed

- CrowdSec agent and firewall bouncer no longer lose connection to the local API (LAPI) on hosts that were previously listening on port `8080`. Previously `agent.yml` hardcoded `listen_uri: 127.0.0.1:8088` in `/etc/crowdsec/config.yaml.local` while leaving `url` in `/etc/crowdsec/local_api_credentials.yaml` and `api_url` in `/etc/crowdsec/bouncers/crowdsec-firewall-bouncer.yaml` on `8080`.
- `bouncer.yml` no longer registers an unused duplicate `firewall-bouncer` when a bouncer is already registered under a different name (for example `cs-firewall-bouncer-<id>` created by the package). When no bouncer exists at all, it registers `firewall-bouncer` with `no_log: true` and writes the generated `api_key` into the bouncer config without displaying it.

### Added

- `crowdsec_lapi_port` (default `8088`) in `inventory/group_vars/all/main.yml` is now the single variable configuring `listen_uri`, `url`, and `api_url` across all three files. Only the URL line is updated (`backrefs: true`); `login`, `password`, and `api_key` are untouched and hidden (`no_log: true`, `diff: false`), and existing file permissions and ownership are preserved.
- `roles/L2_compliance/nist_800_53/si-4/tasks/lapi_port.yml` enforces the safe sequence: write all three files, restart CrowdSec, wait for `http://127.0.0.1:<port>/health` (HTTP 200), restart `crowdsec-firewall-bouncer` (skipped on Debian 13+ and `detection_only`), and verify both agent (`cscli lapi status`) and bouncer (`cscli bouncers list -o json` fresh `last_pull`, without altering the bouncer's `type`/`version` metadata) authenticate, failing with a clear message if either does not. All runtime checks and restarts are skipped in `--check` mode.
- `make check-crowdsec-lapi-port` (part of `make lint`) and Molecule scenario `molecule/crowdsec` (Ubuntu 22.04 with systemd, real CrowdSec, and real firewall bouncer covering upgrade from `8080`, fresh install, idempotence, and firewall enforcement on `192.0.2.10`).

### Upgrade Notes

- **Already-deployed hosts:** on the next compliance run, hosts whose CrowdSec LAPI or credentials were on port `8080` will have only the URL lines aligned to `crowdsec_lapi_port` (`8088` by default), CrowdSec will restart once, LAPI `/health` will be polled, the firewall bouncer will restart (not on Debian 13+ or `detection_only`), and both will be verified to authenticate. Existing `login`, `password`, `api_key`, file modes, and owners are preserved. A second run reports `changed=0`. To keep a host on `8080`, set `crowdsec_lapi_port: 8080` in your private inventory before running.

## [9.10.0] - 2027-01-01

Every new option is off or keeps the previous behaviour. Guide: [OPERATOR_OPTIONS](docs/security/OPERATOR_OPTIONS.md).

### Added

- Edge: `rate_limit.exclude_paths` per site (GET/HEAD on a static prefix or one exact file only; `*.js` style patterns are refused at preflight), `caddy_rate_limit_key` (default `{remote_host}`, unchanged), `caddy_expected_underscore_headers`, and notices for sites without `tls_client_auth`, CSP, Referrer-Policy or Permissions-Policy, and for the shared-bucket key behind a proxy. Missing `ingress_security_profiles` and a wrong `caddy_type` now have their own clear errors.
- Backups: optional daily summary built from the restic repository (`backup_summary_*`, off by default), one entry per item, OK/FAILURE on the first line, repository size against its limit.
- `container-drift-check`: read-only report of what containers really enforce (NoNewPrivs and CapEff from the process) and of containers older than the runtime.
- Host options: `docker_prune_*` (cleanup schedule or removal), `unattended_reboot_*` (reboot window, off) with a pending-reboot notice, `caddy_ghcr_login` (skip the registry login for a public image).
- Observability: `observability_remote_loki_url` (second Loki destination, https only, off) and a notice when no alert contact is set.
- Self-tests: `check-caddy-rate-limit`, `check-backup-summary`, `check-backup-pull-lock`, `check-ops-options`, `check-container-drift` (part of `make lint`).

### Changed

- **Deployed servers:** the apps pull and the backups now exclude each other through a shared lock (`/run/hardened-backup.lock`). A pull that meets a running backup skips the round and exits 0; a backup waits up to `backup_lock_wait_seconds` (1800) for a running pull, then fails. Previously they could overlap, and a pull could recreate an application a backup had paused. Redeploy the backup engine and the apps role to pick it up.
- The ingress catalog checks moved to `tasks/preflight_ingress.yml`; the rendered Caddyfile is byte-identical without the new options.

## [9.9.6] - 2026-12-30

### Fixed

- CrowdSec no longer bans the admin range. fail2ban already ignored it, but CrowdSec had no exemption, so an admin whose address inside the range raised an alert (for example a few failed SSH attempts) was banned by the firewall bouncer and locked out of SSH, which is reachable only from that range.

### Added

- `crowdsec_trusted_cidrs` (default `[admin_cidr]`) lists the addresses CrowdSec never bans. A managed remediation profile puts them first: their alerts are still raised and listed in `cscli alerts list`, but never become a decision. The exemption is the whole admin range by default, matching fail2ban and the Caddy admin match; narrow it to single admin nodes, or set an empty list to turn it off.
- A ban already held on a trusted address is removed on the next run (`cscli decisions delete --range ... --contained`), so a locked-out admin is freed by the deploy itself.
- `crowdsec_ban_duration` (default `4h`, the CrowdSec default) and `crowdsec_profiles_path`.
- `make check-crowdsec-trusted` (part of `make lint`).

### Changed

- fail2ban ignores `admin_cidr` instead of a hardcoded `100.64.0.0/10`, so a custom admin range is exempt from both tools.

## [9.9.5] - 2026-12-30

### Fixed

- `tls_client_auth: cloudflare` works on a clean checkout. The role ships Cloudflare's Authenticated Origin Pulls CA (a public certificate, tracked with a narrow `.gitignore` exception); before, the file was missing and the deploy failed at the certs step.
- The placeholder example pointed at the Origin CA roots (`origin_ca_*_root.pem`), which sign origin server certificates and would have made every Cloudflare connection fail. It is removed.

### Added

- `make check-origin-pull-ca` (part of `make lint`) and a preflight in the certs tasks: the CA must be the official one (pinned SHA-256), a real certificate, and valid for at least 30 more days, or the run stops with a clear message.
- The ingress example documents that Authenticated Origin Pulls must be enabled in Cloudflare first, that it is worth trying on one site, and that `tls_client_auth`, `csp`, `referrer_policy` and `permissions_policy` are only emitted when set per site.

## [9.9.4] - 2026-12-30

### Fixed

- MySQL and MariaDB dumps work on MariaDB 11 images: they ship `mariadb-dump` and no `mysqldump`, so every dump ended with exit status 127. The runner now asks the container which client it has (`mariadb-dump`, else `mysqldump`), so MySQL and older MariaDB keep working. The dump uses `--single-transaction`, so InnoDB tables are dumped from one consistent snapshot without locking them.
- The default account of a MySQL or MariaDB profile without `db_user` is `root`; it was `postgres`, which no MySQL server has.
- A profile that names its engine by `db_type` only (`postgres`, `mysql`) or by an alias (`postgres`, `postgresql`, `mysql`, `mariadb`) is dumped; before, the runner logged "unsupported" and exited 0. A database whose engine the runner cannot dump now fails the run.

### Added

- `make test-backup-mysql` (and a CI job) runs the real engine against MariaDB 11, MariaDB 10.11 and MySQL 8.4 containers, including a wrong password, because simulations did not catch the missing client.

## [9.9.3] - 2026-12-30

### Fixed

- The deploy-time resolution of a container's mounts no longer reads a broken `docker inspect --format` as "container absent". The template was missing its `{{end}}`, so every app was marked absent and its `/etc/restic/db-<app>.env` was never created. The template is fixed, and any `docker inspect` failure other than "No such object" now fails the deploy instead of skipping the app.
- A container with several mounts is now resolved correctly at backup time: the mounts were printed on one line without a separator, so every mount after the first never matched and its volume was skipped.
- A volume backup no longer fails on files that only their owner may read: the throwaway tar container keeps `--cap-drop ALL` and adds only `DAC_READ_SEARCH` (read access). The same change applies to the quiesced path.
- A volume or ClickHouse archive that fails while it is being written no longer leaves a partial snapshot behind: both now use `--stdin-from-command`, like the database dumps.
- Tier1 finds PostgreSQL images that do not have `postgres` in their name (`pgvector`, `postgis`, `timescale`, `pgautoupgrade`), and names a container whose image looks like an unsupported database instead of ignoring it.
- Tier1 PostgreSQL dumps clear a `PGHOST` inherited from the container and use the container's own `POSTGRES_PASSWORD` or `POSTGRES_PASSWORD_FILE` (read inside the container, never on a command line), so a server that asks for a password even on its local socket can be dumped.
- Tier1 Valkey dumps are read with `docker cp`, so the container's user, capabilities and file modes cannot make the dump unreadable, and a `SAVE` that does not answer `OK` is logged instead of swallowed.
- A declared volume that is not mounted in the container now fails the run (the other resources are still backed up) instead of being skipped with exit 0.
- A failed `backup-tier1.service` now raises the same failure alert as the per-app units.
- `notify-telegram.sh` is installed by the engine on every backup host (it was only installed by the stack-backup path) and accepts a single message argument, which is what `backup_alert_command` passes. The three-argument summary form is unchanged. The message is now URL-encoded.

## [9.9.2] - 2026-12-28

### Fixed

- A change to a config file that the observability stack mounts (scrape targets, Loki, Grafana provisioning and alert rules, blackbox modules, Alloy) now reaches the running service. Before, the file was rewritten but the container kept the config it started with, so a removed scrape target stayed active and reported `up=0` until the container was restarted by hand. Each service now carries a label with the checksum of its mounted files: Compose recreates exactly the services whose label differs, so the next monitoring deploy also converges a host that already has a stale container. The Molecule L3 scenario drops a scrape target and checks that only the VictoriaMetrics label changes.

## [9.9.1] - 2026-12-28

### Changed

- `roles/L1_os_baseline/debian_12` and `ubuntu_22.04` are now `debian` and `ubuntu`: they are the shared task sets for every supported release (Debian 12 and 13, Ubuntu 22.04, 24.04 and 26.04). No variable or behavior changes.
- Ubuntu 26.04 is tested in the Molecule L1 scenario in CI, next to Debian 12 and 13 and Ubuntu 22.04 and 24.04.

### Fixed

- Package holds no longer keep security fixes out: the kernel, OpenSSH and systemd are not held any more (`unattended-upgrades` installs their security updates), and every L1 run releases the holds an older release left on them (`l1_released_holds`, minus anything the inventory still pins). Holds now run on Debian and Ubuntu (they only ran on Debian) and only hold packages that are installed, so a pinned package that is not installed yet is skipped instead of held. Hosts that listed those packages in their own `pinned_packages` keep them held.
- Tier1 no longer fails every run on a Valkey that keeps nothing on disk: it is skipped with a clear log line only when its configuration shows persistence is off (`save` empty and `appendonly no`, read from the server or, when it asks for a password, from its own command line). A Valkey that may persist and cannot be dumped is still a failure.
- On Ubuntu the `motd-news` timer and service are masked: the banner cleanup removed the exec bit of the script, so the timer failed on every run (`203/EXEC`) and left a failed unit behind.
- The README lists the 13 application profiles that exist (it said 8); AGENTS.md no longer hard-codes a stack count.

## [9.9.0] - 2026-12-28

### Removed

- Portainer is gone from the suite: the `portainer` role, `playbooks/l6/portainer.yml`, `make deploy-portainer`, the `apps/portainer` profile, the manager variables (`inventory/group_vars/all/managers/`, `enable_portainer`, `portainer_*`) and the Tailscale ACL ports that only served it (9000, 9443 and 8000 towards the brain). The nuke playbook no longer has a `portainer` tag. Container visibility moves to the observability stack (see the roadmap). Remove `managers/portainer.sops.yml` and its `.sops.yaml` rule from your private config; leftovers on hosts can be deleted with `make prune-leftovers` (`prune_volumes`, `prune_files`). `make check-no-real-hosts` now also fails if a Portainer reference comes back.

### Fixed

- `make prune-leftovers` no longer treats an image pinned by digest as a leftover: docker lists it as dangling while a container runs from it, so the run stopped on it. Images are now matched against the image of every container.
- The Tier1 database backup (`backup-tier1`) no longer keeps a failed dump as a snapshot. It dumps PostgreSQL with the account the container was created with (`POSTGRES_USER`, or `TIER1_PG_USER`) instead of assuming `postgres`, stores each dump with `--stdin-from-command` so a failing dump saves nothing, and keeps going with the other databases before ending non-zero.
- The platform version shown on the servers (MOTD banner) had a stale default and three definitions. It now has one, read from the release version in `pyproject.toml`; `make check-platform-version` fails when the changelog or the lock file disagree with it.

### Changed

- The nuke guard no longer protects `brain-1` and `muscle-1` by name: protection is data and lives in the private inventory (`nuke_protected=true` on the host, or the `production` group). Set it before updating, otherwise those hosts are no longer protected.
- No tracked code or default names a specific server any more: the FastAPI example profile targets the `muscle` group, the Tier1 legacy backup tag is the inventory hostname, and the unused `cloud_provider` group variable is gone. `make check-no-real-hosts` fails when one comes back.
- A brain no longer ships Caddy logs: its observability stack has no Alloy service and no Caddy log mount (`observability_ship_caddy_logs: false` for the brain group; hosts that ship Caddy logs keep the default `true`).

## [9.8.0] - 2026-12-28

### Added

- `make lock-bootstrap-access TARGET=<host>`: closes the access a provider image left behind. It removes the sshd drop-ins listed in `bootstrap_ssh_files`, locks (expires, no shell, never deletes) the accounts in `bootstrap_lock_users`, and disables the units in `bootstrap_disable_units`. It refuses the account in use and any account sshd still allows, validates the sshd configuration before reloading it, and `CHECK=1` changes nothing.

### Fixed

- `make prune-leftovers` refuses the filesystem root and any path with `.` or `..` segments or repeated slashes, and keeps dangling images that a container still uses instead of stopping on them.

## [9.7.0] - 2026-12-28

### Added

- `make prune-leftovers TARGET=<host>`: removes dangling images, anonymous volumes no container uses, and the images, named volumes and paths listed in `prune_images`, `prune_volumes` and `prune_files`. An image or volume that a container (running or stopped) still uses stops the run before anything is removed, system directories are refused, and `CHECK=1` prints the plan and removes nothing. `prune_old_kernel_packages` also purges kernel packages that apt no longer needs.

## [9.6.0] - 2026-12-28

### Changed

- Public web exposure is closed by default and set per role. A brain opens no public port. A muscle accepts only `443/tcp`, only from the Cloudflare ranges (`inventory/group_vars/all/cloudflare.yml`, single source also used for Caddy's trusted proxies); port 80 and HTTP/3 (`443/udp`) are closed. The rule also filters container-published ports (forward chain, `ct status dnat`), not only the input chain. New variables `firewall_public_web_ports` and `firewall_public_web_sources`; the dead `firewall_allow_*`, `firewall_ssh_*` and `firewall_docker_*` group variables are gone. `make check-cloudflare-ranges` compares the ranges with Cloudflare's official lists.
- A brain is reached only through Tailscale and never runs Caddy: the edge playbook and role refuse a brain, `make deploy-edge` defaults to the muscle group, and the template no longer lists brain in `ingress`. Grafana is published on loopback only and exposed on the tailnet through Tailscale Serve (HTTPS), with the observability network created by the L3 stack itself.
- The private-configuration examples now live only in `config-template/`: `hosts.ini.example`, `ingress.yml.example`, `secrets.sops.yml.example` and `secrets.yml.example` moved there from `inventory/`, and `make config-init` seeds everything with one copy. The public `inventory/` holds no example files. `make sops-init`, `scripts/setup.sh`, CI and the docs follow the new paths.

### Fixed

- `make deploy-hardening CHECK=1` no longer aborts on a brain: the Tailscale ACL token exchange and policy validation are read-only and run in check mode, only the apply is skipped.

### Removed

- Unused examples: `apps.yml.example`, `portainer.sops.yml.example`, the two `host_vars/*.yml.example` files and the root `.sops.yaml.example` (the template ships its own `.sops.yaml`).

### Added

- `make remove-edge TARGET=<brain host>`: removes an old Caddy edge (containers, images, compose files, origin certificates) from a brain through hardened; supports `CHECK=1`.
- `make check-public-addresses`: fails when a tracked file carries a bare address outside the documentation and placeholder ranges. Example addresses in `docs/operations/HOST_CLASSES.md` now use documentation ranges.
- `make check-config-init`: seeds an empty directory, checks the result is complete and that no example file or referenced example path is out of place.

## [9.5.1] - 2026-12-28

### Fixed

- Moving a host to its own backup bucket now initializes the stack repository in the new bucket. The deploy used a marker file to decide whether to run `restic init`; the marker survived the move, so the new, empty repository was never created and the deploy failed at the accessibility check. It now probes the repository (`restic cat config`) and initializes only when it does not exist.
- `make deploy-backup-engine CHECK=1` and `make deploy-backup-stack CHECK=1` no longer fail on a host that has no backups yet: the restic binary permissions and the timers that the run itself creates are tolerated in check mode.

## [9.5.0] - 2026-12-27

### Added

- Backup engine: `method: sqlite` profiles. The engine takes an online copy of a live SQLite database inside the container, checks it with `integrity_check`, stores it in restic, and then prunes snapshots older than `retention_within` (default `30d`). A missing or damaged database stores no snapshot and prunes nothing.
- `make verify-restore TARGET=<host>`: restores the latest snapshot of each SQLite and PostgreSQL app into a private scratch directory, checks it (SQLite integrity check; PostgreSQL loaded into a disposable container with no network) and prints counts only. It never touches live data and always deletes the copy.
- `make check-config` refuses two hosts that name the same `restic_r2_bucket`, and a host with its own bucket whose `host_vars/<host>.sops.yml` lacks the bucket credentials. Docs describe the one-bucket-per-host setup.
- `waf_no_audit_paths` (service option) and `caddy_waf_no_audit_paths` (host variable): URI prefixes whose URL carries a secret. The WAF still inspects and blocks them but writes no audit entry, and the runtime log leaves the WAF logger out because it prints the URL too.
- `access_log.drop_headers`: request headers removed from a site's access log, such as `Referer`.
- `make check-waf-privacy` runs the pinned caddy-waf image against a real 4xx and fails if a secret URL or a request body reaches the audit or runtime log.

### Fixed

- The edge now sends `X-Forwarded-Proto` to every upstream that uses the standard proxy headers, not only those that also set `forwarded_for`, so an app behind TLS builds https links.
- The placeholder for UI-managed WAF files no longer asks for the request body parts in the audit log.

## [9.4.0] - 2026-12-27

### Added

- `make check-config` refuses a repeated key in the private configuration's YAML files. YAML keeps the last of two equal keys, so a line added next to an old one can be silently overridden.
- The Molecule workflow has a `Molecule result` job that always runs and fails when the scenario selection or any scenario fails, so it can be a required check even when a change selects no scenario. A change under `roles/_shared/` now runs every scenario.

### Changed

- Caddy WAF image v3.10.0 (Coraza 3.9.0, CRS 4.32.0), pinned by digest. Coraza now answers 400 to some Content-Types and multipart filename forms, and CRS 4.32 adds a filename filter and SQLi rule 942570: check upload routes in detection mode first.
- The Coraza audit log is also rotated by size (`caddy_audit_log_max_size`, default `100M`, checked at each daily logrotate run) in addition to the age limit (`caddy_audit_log_retention_days`).
- The Caddy edge no longer sends `preload` in `Strict-Transport-Security`. The value comes from `caddy_hsts_header` (default `max-age=31536000; includeSubDomains`); set it to add `preload` once the domain is meant for a preload list.

### Fixed

- Check mode: the shared Docker user-namespace detection now reads the host in check mode too. Before, a `--check --diff` run resolved every bind-mount owner to the container uid and reported ownership changes (for example on the Caddy certificates and data directories) that a real run never makes.
- Backup engine: a failing database dump no longer leaves a (near-empty) snapshot behind. The dump now runs through `restic backup --stdin-from-command`, so the run fails with no snapshot, and a failed `backup-engine-<app>.service` starts `backup-engine-failed@.service`, which runs `backup_alert_command` (default: a line in the journal at error level).
- Backup role: a host that already has a different restic version now gets the pinned one (the binary was only installed when absent, so the version assert failed on such a host).
- Caddy certificate expiry checks no longer fail on a controller whose locale is not English (the month name printed by `openssl` was parsed with the locale).
- Backup engine check mode: the restic version assert is skipped when the binary is not installed yet, and enabling a timer whose unit this run would create no longer fails.

## [9.3.0] - 2026-12-27

### Added

- Backup profiles accept `backup.db_auth: socket` (opt-in, default `password`): the engine dumps through the database's local socket inside its container and needs no `backup_db_<app>_password` in SOPS. Meant for a database whose only account is the app's own, whose password is a generated app secret. The official PostgreSQL image trusts its local socket, TCP still needs the password.
- `config-template/scripts/seed-secrets.sh HOST APP`: one generic command to create or complete an app's SOPS-encrypted secrets from `apps/HOST/APP/secrets.spec` (names only). It asks only for what is missing (hidden), generates random values, hashes a password with a pinned image, derives values such as database URLs from their sources, keeps existing values, rotates one secret with `--replace`, and refuses to rotate those marked `immutable`. Recipients come from the `.sops.yaml` rule of the host folder; it fails with fewer than two.

- L5 apps: `secrets_sops` in a manifest entry delivers each secret as its own file under `/srv/app/<app>/secrets` (0400, never in the container environment or in `docker inspect`), owned by the container user inside the user-namespace remap (`secrets_uid`). Compose reads them as file secrets. The pull run recreates the services whose secret files changed after they started. `.env` delivery still works for apps not yet moved.
- `docs/security/SECRETS.md`: what the secret handling protects, the accepted risk and the response steps for a suspected compromise.

### Changed

- The L5 pull run keeps its Docker registry credentials and Ansible temporary files in a private tmpfs under `/run/hardened-apps`, so they never reach the disk (both the remote and local Ansible temp directories).
- The volumes backup excludes `/etc/hardened-apps` (deploy key and age key).

### Fixed

- `seed-secrets.sh`: a `secrets.spec` line may end with a `# comment` (the shipped example did not parse), which is now shown before the prompt as its description, a `derive=` template may contain spaces, and the `saved:` lines list only the names of their own file (they listed every name).
- `make deploy-apps CHECK=1` completes on a host that has no L5 bootstrap yet.
- `make deploy-edge CHECK=1` now runs on a host that has no edge yet: the certificate expiry warning skips empty values, the bind-mount preflight and the image digest checks run only for real deploys, and the simulation stops before the containers start, since those steps need files and images a simulation cannot create.

## [9.2.0] - 2026-12-26

### Added

- `apps_pull_timer_enabled` (default true): set false to install the L5 pull units but leave the timer stopped until the deploy key is registered.
- `config-template/scripts/deploy-tag.sh`: shows what changes, refuses a dirty tree, a HEAD that is not the pushed main or an unencrypted `*.sops.*` file, and signs the deploy tag only after typed confirmation.

### Fixed

- Every `make` deploy-\* target now honours `CHECK=1` (`--check --diff`); `deploy-apps` and `deploy-lockdown` among others silently applied before. A lint self-test derives the targets from the Makefile and pins it.
- Collections are installed from their official GitHub repositories, pinned to the exact commit of each release (including `community.library_inventory_filtering_v1`), so an Ansible Galaxy outage no longer blocks CI.
- `deploy-tag.sh` refuses a `*.sops.*` file without SOPS metadata and at least two `ENC[` tokens (the MAC is one); a file with decrypted values can no longer be tagged.

## [9.1.0] - 2026-12-26

### Added

- L5 applications by pull: `make deploy-apps` installs a signed, hash-pinned `ansible-pull` machinery; servers converge compose apps (digest-pinned images, `.env` from SOPS with a per-server age key, registry login only during `up`) from a private repository. See `docs/operations/APP_DEPLOYMENT.md`.
- `HARDENED_CONFIG` points every target at a private configuration directory (default stays in-repo `inventory/`); `config-template/`, `make config-init`, `make check-config` (refuses unencrypted `*.sops.*`, key material, placeholder recipients; warns on hardened version drift).
- L4 edge options (all opt-in, default output unchanged): `allowed_paths` (404 for everything else), `body_guard.exceptions`, `proxy_headers.read_timeout`/`write_timeout`, `caddy_server_timeouts`, per-site `access_log.drop_client_ip`/`redact_uri`.

### Fixed

- L2 hardening: `--tags` runs no longer lose host facts (explicit always-tagged fact gathering).
- L2 hardening: purging ufw works when the package is on hold.

## [9.0.6] - 2026-12-26

### Fixed

- Moving a host to a newer pinned Docker failed with "Held packages were changed and -y was used without --allow-change-held-packages": the role holds `docker-ce` and `docker-ce-cli`, but the pinned install did not allow apt to change held packages. It does now, and the hold task still re-asserts the hold afterwards.
- `make run PLAYBOOK=playbooks/l2/hardening.yml TAGS=tailscale` finished green without installing anything: the role include did not carry the `tailscale` tag, so only the always-tagged tasks ran (`ok=4 changed=0`). The include now carries it, so a Tailscale-only run upgrades the held package.

## [9.0.5] - 2026-12-25

### Changed

- Tailscale is pinned to 1.106.6, the newest release published in the apt repository for Debian 12, Debian 13 and Ubuntu 22.04, 24.04 and 26.04 on amd64 and arm64. Hosts that already have Tailscale are upgraded in place and `tailscaled` restarts.
- Docker Engine is pinned to 29.10.2 on every supported distro (it was 29.5.3). A host running a newer engine would otherwise be downgraded by the role. The engine restarts on hosts that move to the new version.

### Fixed

- The volumes backup could exit 0, and show a green unit, without anything reaching the repository: a missing or empty `backup-paths.conf`, a list with no existing path, or a fatal `tar` error (exit 2 or more) while `restic` accepted the truncated stream. All three now fail the run. A failing `restic forget` is logged as a warning instead of being swallowed, and a timeout of the 15 minute limit is logged as such.
- `make lint` now self-tests the backup script (`make check-backup-wrapper`).

### Removed

- The unused `tailscale_gpg_key_url_debian` and `tailscale_gpg_key_url_ubuntu` variables. The role builds the repository and key URL from the distro and release.

## [9.0.4] - 2026-12-25

### Added

- L4 edge options, all off by default so existing hosts render the same Caddyfile (apart from the fix below): `caddy_client_ip_headers` (for example `CF-Connecting-IP`), `caddy_trusted_proxies` (Cloudflare IPv4 and IPv6), `caddy_access_log_roll_size`, `caddy_access_log_roll_keep` and `caddy_access_log_roll_keep_for`, `caddy_external_networks` and `caddy_audit_log_retention_days`.
- Per-site options in `ingress_services`: `rate_limit` (own zone, `{client_ip}` key), `encode`, `max_body_size`, `waf_extra_directives` (the site gets its own WAF snippet), `referrer_policy_if_missing`, `extra_headers`, `remove_headers` and, under `proxy_headers`, `real_ip`, `forwarded_for`, `dial_timeout` and `response_header_timeout`. See `ingress.yml.example`.
- The edge refuses to deploy, before touching the running container, when a network listed in `caddy_external_networks` does not exist. The role never creates those networks: the app that owns them sets their subnet and bridge name.
- `caddy_memory_limit` (default `1G`, the previous fixed value) and `caddy_cpu_limit` (default empty, unlimited) set the edge container limits per host. Coraza buffers request bodies in RAM, so raise it where `SecRequestBodyLimit` allows large uploads.
- Per-site `body_guard`: one `route` that runs rate limit, perimeter rules, a 415 for any body that is not one of `content_types`, body limits (a small default and a bigger one for one content type on chosen paths) and then the WAF, without touching the global `order coraza_waf first`. Without it Coraza reads every body first, so a large `application/octet-stream` POST can use gigabytes of RAM and minutes of CPU before any size limit applies.
- `caddy_audit_log_retention_days` installs a logrotate rule (copytruncate) for the Coraza audit log, which Caddy cannot rotate.

### Fixed

- **`trusted_proxies` never trusted anything.** The ranges were written as a block under `trusted_proxies static { ... }`, a form Caddy accepts silently and ignores, so the Cloudflare list had no effect. They are now written on the `static` line. On hosts that did not set `caddy_client_ip_headers` the only visible change is the `client_ip` field of the access log, which now reflects the visitor Cloudflare reports in `X-Forwarded-For`; routing, rate limits and the VPN restriction still use the connection address.
- The Cloudflare IPv6 ranges are now trusted too (they were missing).
- `make run ... CHECK=1` on `playbooks/site.yml` aborted at "Parse currently advertised Tailscale tags" because the read-only `tailscale status --json` was skipped in check mode. It now runs in check mode too.

## [9.0.3] - 2026-12-25

### Fixed

- The Docker address pool was `172.80.0.0/16`, a public range, so containers on networks created from it were not matched by the nftables rules that let containers reach the host (`docker_to_host_tcp_ports`, ICMP, exporter scraping), which only accept `172.16.0.0/12`. The pool is now `docker_address_pool_base` (default `172.26.0.0/16`, `/24` per network) and `make check-docker-pool` (part of `make lint`) fails when it leaves `172.16.0.0/12`.

### Upgrade notes

- Existing Docker networks keep their current subnet; only networks created after the change use the new pool. Changing `default-address-pools` restarts the Docker daemon, and Docker documents that live-restore may not keep containers running when daemon-level options such as bridge addresses change, so apply it in a maintenance window or keep the old value on a running host with `docker_address_pool_base` in its `host_vars`.

## [9.0.2] - 2026-12-25

### Fixed

- The lockdown check that refuses a leftover first-deploy SSH rule no longer depends on `controller_ip`: on a rerun over Tailscale that variable holds the Tailscale address, so a rule for the old public address went undetected. It now rejects any `ip saddr <address> tcp dport 22 accept` other than the Tailscale range, on disk and in the live input chain (`assert_no_bootstrap_ssh_rule.yml`).

## [9.0.1] - 2026-12-25

### Fixed

- **Lockdown left the first-deploy SSH rule open in the firewall.** With `bootstrap_mode=true` the lockdown re-rendered `ip saddr <controller_ip> tcp dport 22 accept` and tried to delete it with a regex anchored at line start, but the rendered line is indented, so it never matched and a rerun without `bootstrap_mode` did not change the file. The lockdown now renders the ruleset without the exception and fails (before creating the lockdown marker) if the rule is still on disk or in the live input chain. SSH stayed denied by `AllowUsers`, so only the firewall layer was affected. Run `playbooks/l2/lockdown.yml` again on hosts locked down with 9.0.0.

## [9.0.0] - 2026-12-25

Breaking: `make nuke` now requires `TARGET`, the nftables `forward` chain is default-drop and the Docker range no longer reaches every host service. Review `docs/operations/OPERATIONS_RUNBOOK.md` before upgrading.

### Added

- **Real L3 observability tests**: the `L3_observability` Molecule scenario renders every stack template and asserts digest pins, hardening flags, loopback/Tailscale-only publishing, scrape targets, retention and alert rules. It runs in CI.
- **Weekly full Molecule run** (Monday 06:00 UTC), so drift on `main` surfaces without per-push runs.
- **Nuke guard inventory marker**: any host with `nuke_protected=true` is never a valid target; one protected host in the target list stops the whole run.
- **`scripts/vm-lab.sh`**: persistent single-VM lab for rehearsals.
- **Ubuntu 24.04 (noble) and 26.04 (resolute) support** on amd64: the L1 gate accepts 22.04, 24.04 and 26.04 (anything else fails loudly), with Docker Engine pins and a noble Molecule platform, validated in QEMU VMs including a reboot. Releases after 22.04 keep universe in a deb822 `ubuntu.sources` file, so the universe check no longer adds a conflicting second source.
- **Debian 13 (trixie) support** on amd64: L1 baseline, L2 compliance and the Docker Engine pin, proven by Molecule platforms and by a QEMU VM run (live controls and SSH after reboot). See `docs/operations/COMPATIBILITY_MATRIX.md`.
- **`scripts/vm-test.sh`**: single-VM QEMU harness (2 GB, 2 CPUs, user-mode network) that checks live auditd, nftables, sysctl, Docker firewall behaviour and a reboot.
- **Nuke guard** (`playbooks/ops/nuke_guard.yml`): `make nuke` needs `TARGET`, refuses `all`, and never acts on `brain-1`, `muscle-1` or the `production` group.
- **`docker_to_host_tcp_ports`** (default `[]`): TCP ports containers may reach on the host.
- **CI scenario coverage check**: the Molecule detect job fails when a `molecule/*` scenario is neither mapped nor exempt; `nuke_guard` added.
- **Stale backup alarm**: `restic-backup-stale.timer` fails when no backup succeeded in 26 h, independent of Telegram delivery.
- **Molecule in CI** (`.github/workflows/molecule.yml`): runs only the scenarios whose roles changed, with timeouts and superseded-run cancellation.
- **`make check-apps`**: enforces localhost-bound ports, digest pins and memory limits on `apps/*/docker-compose.yml` (part of `make lint`).
- **Engine-Specific Firewall Extension Point (`nftables_extra_input_rules`)**: Added `nftables_extra_input_rules: []` in `roles/L2_compliance/defaults/main.yml` and rendered it inside `chain input` in `nftables_rules.yml` after `allowed_ports` and before the `2019/2020` admin drops. Backward-compatible byte-for-byte with `v8.0.0` when empty (see `docs/architecture/adr/ADR-10.md`).

### Changed

- **cAdvisor** image is now pinned by digest (found by the new L3 test).
- **Firewall**: containers in `172.16.0.0/12` no longer reach every host service (ICMP plus `docker_to_host_tcp_ports` only), and the nftables `forward` chain is default-drop, allowing established traffic and Docker or Tailscale interfaces. Containers keep reaching the exporter ports (9100 and cAdvisor) when metrics exporters are enabled, and `systemctl restart nftables` no longer wipes Docker's tables (unit drop-in), so published ports survive it.
- **restic**: the host binary moved from 0.19.1 to 0.20.0 to match the container image, and the backup role asserts both share one version.
- Documentation: validation scope rewritten (production on up to 2 Brain and 10 Muscle nodes; 3 Brain / 30 Muscle scale test in progress), supported systems restricted to Debian 12 and Ubuntu 22.04, standards described as "mapped to" instead of "compliant", Tailscale described as a private mesh, README badges aligned to dynamic open-source endpoints, and `SECURITY.md` updated for `8.x`.
- Toolchain & CI/CD: added deterministic `tools/` installer (`tools/install.sh`, `tools/versions.mk`), Trivy/exception/dockerignore Make targets, `uv` + `docker-compose` Dependabot coverage, and consolidated GitHub Actions into `lint.yml`, `test.yml`, and `build.yml`.

### Security

- Images: bumped and pinned by digest caddy-waf v3.9.1, caddy-waf-ui v1.4.9, VictoriaMetrics v1.159.0, Loki 3.7.11, Grafana 13.4.1, Alloy v1.23.0, node-exporter v1.13.1, blackbox-exporter v0.30.0, restic 0.20.0 and Portainer 2.39.9 (LTS).
- Dependencies: upgraded `wcmatch` (`10.1` -> `11.2`) to resolve `CVE-2026-132276` and pinned `[dependency-groups]` in `pyproject.toml`.
- Containers: isolated `apps/portainer/docker-compose.yml` behind `tecnativa/docker-socket-proxy:v0.6.0`, added `cap_drop: [ALL]` to `observability-stack-docker-compose.yml.j2`, added `cpus`/`pids` resource limits across `apps/*/docker-compose.yml`, and aligned `.dockerignore` to depth-matching secret exclusions.

### Fixed

- Backup wrapper no longer exits 0 when a backup fails, and `notify-telegram.sh` reports delivery errors instead of swallowing them.
- L2 Molecule scenario: replaced a whitespace-fragile nftables assertion that failed on `main`, and pinned the public port contract (80, 443, 41641 only).
- L1 baseline is now idempotent on re-runs (apt cache refresh no longer reports changed); found by [platform-labs Lab 1](https://github.com/Developmi/platform-labs/tree/main/labs/01-k3s-hardened).

## [8.0.0] - 2026-11-05

### Added

- **Zero Trust Developer Workstation Baseline**: Published `docs/security/DEVELOPER_WORKSTATION_GUIDE.md` establishing a vendor-agnostic Zero Trust client architecture (NIST SP 800-207) with full-disk encryption (FileVault, BitLocker, LUKS), hardware-backed keys (`ed25519-sk`), and MFA-enforced perimeter access.
- **Deterministic Make Toolchain Contract**: Standardized developer and automation entrypoints with `make doctor`, `make tools`, `make test-security`, and `make release-ready`.
- **Operational Scale & Sizing Boundaries**: Documented capacity ceilings for Bare Metal / VPS topologies (Brain: 1–3 High-Spec, 3–5 Low-Spec; Muscle: 50–100 workers) prior to hyperscale K8s orchestration in `docs/architecture/ARCHITECTURE.md`.
- **Automated Tailscale Serve UI Activation**: Integrated dynamic Tailscale Serve activation for Caddy WAF UI based on host group membership (`muscle`), eliminating per-host variable configuration.

### Changed

- **Unified NFTables Firewall Engine (Breaking)**: Standardized entire cluster exclusively on native `nftables`, completely purging legacy `ufw` and iptables wrappers across L1 OS baseline and L2 compliance. Added strict Molecule TDD assertions verifying `ufw` package removal and active `nftables.service`.
- **Ingress & Secrets Decoupling**: Decoupled `ingress_services` catalog from SOPS encryption into tracked `ingress.yml.example` and gitignored `ingress.yml` to prevent merge conflict friction and protect client domain confidentiality without encrypting non-secret routing topology.
- **Unified Caddyfile SSOT**: Removed `.example.j2` copy requirement in favor of a single tracked `Caddyfile.j2` incorporating global `metrics` directive aligned with upstream.
- **Upstream Caddy WAF Upgrade**: Pinned `ghcr.io/developmi/caddy-waf:v3.6.2` (Coraza v3.8.1, CRS v4) with cryptographic multi-arch sha256 digest validation.
- **Tailscale Configuration Centralization**: Consolidated Tailscale variables strictly under `inventory/group_vars/all/tailscale.yml` and SOPS secrets, eliminating redundant per-host overrides.

### Removed

- **Local Endpoint Hardening & Pop!\_OS Conditioning (Breaking)**: Completely purged `playbooks/ops/local-devices.yml` (-596 lines), `make deploy-local` target, `[local]` inventory groups, and Pop!\_OS desktop normalization hacks (`_os_family`) across Docker, Tailscale, and firewall rules in accordance with YAGNI and server-only scope.

### Fixed

- **Preflight Toolchain Compliance**: Replaced legacy `pip` reference in roadmap with `uv tool run` and documented upstream container entrypoint requirement in Twenty CRM compose worker.
- **Ansible Facts Consistency**: Standardized `ansible_date_time` references in Caddy roles to prevent undefined variable evaluations under gathered facts.

## [7.0.0] - 2026-10-27

### Added

- **Platform Hardening v2**:
  - Configured post-quantum SSH key exchange algorithms (`sntrup761x25519-sha512@openssh.com`) alongside strict Curve25519 primitives.
  - Implemented passwordless `sudo` privileges scoped strictly to `dev_admin`.
  - Added hardened, centralized login MOTD banner with dynamic platform version definition.
  - Deployed per-file `auditd` File Integrity Monitoring (FIM) rules guarding Caddy, ingress configs, and authentication barriers.
  - Introduced controlled rolling reboot (`make reboot TARGET=<host>`) and safe package upgrade (`make upgrade TARGET=<host>`) operational workflows.
- **Unified Backup Engine & Quiesce Library (Phase 6)**:
  - Consolidated backup operations into a single per-app backup engine under `roles/L6_runtime/backup/`.
  - Introduced declarative backup schema for application profiles (`apps/<name>/backup.yml`) supporting database adapters (Postgres, MariaDB, ClickHouse) and filesystem snapshots.
  - Added automated quiesce and unquiesce lifecycle hooks ensuring transactional consistency before snapshot generation.
  - Implemented multi-destination storage provider abstraction supporting Cloudflare R2, S3-compatible endpoints, and local secondary medium seeding (`restic copy`).
  - Added automated restore verification routines emitting auditable evidence reports.
- **Caddy WAF Ingress & Sidecar UI**:
  - Integrated `ghcr.io/developmi/caddy-waf:v3.6.1` with OWASP CRS 4.30.0, Coraza 3.7.0, and Coraza-Caddy 2.6.1.
  - Deployed `caddy-waf-ui:v1.4.0` sidecar administrative dashboard bound exclusively to Tailscale Serve on the control plane (no public port exposure).
  - Added deploy-time sha256 container image digest gating.
  - Added operational Makefile targets for edge proxy management: `verify-caddy`, `heal-caddy`.
- **Container Runtime Containment**:
  - Enforced strict least-privilege security controls across containerized stacks: `security_opt: [no-new-privileges:true]` and `cap_drop: [ALL]` applied to backup runners and L3 observability services.
  - Bound proxy ingress on Plane (`apps/plane/docker-compose.yml`) to loopback (`127.0.0.1`) to eliminate unintended external host exposure.
- **Molecule Testing Framework**:
  - Full automated integration testing coverage across platform layers using Molecule Docker driver: `backup`, `L1_os_baseline`, `L2_compliance`, `L3_observability`, and `L4_networking`.
  - Systemd-enabled Debian 12 (`bookworm`) and Ubuntu 22.04 (`jammy`) platform support with converge, idempotence, and assertion verification.
  - Makefile orchestrator targets `make test` and `make test-layer LAYER=<name>`.
- **Secrets Management Architecture (SOPS + Age)**:
  - Replaced monolithic Ansible Vault with SOPS + age using native `community.sops.sops` vars plugin.
  - Granular file encryption with regex path scoping (`.sops.yaml`) and decoupled manager variables (`managers/portainer.sops.yml`).
  - Native Makefile targets: `sops-init`, `sops-edit`, `sops-encrypt`, and `sops-view`.

### Changed

- **Toolchain Modernization**: Upgraded runtime floor to Python `>=3.14`, pinned `ansible-core==2.21.1`, and aligned `ansible-lint==26.6.0`.
- **Backup Stack Pinning**: Pinned Restic binary and container image to `0.19.1` with per-architecture sha256 verification on AMD64 and ARM64.
- **CI/CD Hardening**:
  - Pinned all GitHub Actions to full 40-character commit SHAs.
  - Scoped GitHub token permissions strictly to `contents: read` and disabled credential persistence in `actions/checkout`.
  - Integrated `zizmor` GitHub Actions workflow security audit into PR validation.
  - Pinned Gitleaks scanner to license-safe release `v8.23.3` with verified SHA256 checksums.

### Security

- **Supply Chain Vulnerability Eradication**:
  - Regenerated lockfile dependencies (`uv.lock`) resolving 17 known vulnerabilities (1 CRITICAL, 6 HIGH) across transitive dependencies (`certifi`, `black`, `filelock`, `virtualenv`).
  - Integrated `pip-audit==2.10.1` into `dev` dependency group and aligned local validation with GitHub Actions (`uv run pip-audit --path .venv`).
  - Enforced pre-commit and CI secrets scanning baseline to guarantee zero plaintext credentials or unencrypted `.sops.yml` files enter version control.

### Removed

- Retired legacy `backup-db` role in favor of the unified L6 backup engine.
- Purged dead and orphaned secrets from templates and inventories (`portainer_url`, `portainer_username`, `portainer_password`, redundant observability network keys).
- Eliminated legacy unpinned `uvx` invocations in security workflows.

## v6.1.0-dev (2026-08-02)

### Added

- Shared Docker user-namespace remap detection include used by the observability, ingress, and runtime layers to compute effective UID/GID and subordinate range offsets
- `shared_network_name` inventory variable as the single source of truth for the shared external Docker network; L4 edge and L6 manager roles now reference it instead of hardcoding
- Interactive L3 pre-flight gate when the observability stack requires an external network that is missing: a y/N prompt (30 s timeout) instructs the operator to deploy the L4 stack first, and a declined answer stops the play cleanly
- NIST 800-53 compliance evidence collection (AC-2, AU-12, CM-7, SC-7, SI-4, SC-28) writing per-control reports under `/srv/evidence/nist/<control>/`
- Grafana 13-compatible alert rule provisioning with a fixed VictoriaMetrics datasource UID
- Conditional Telegram contact point in the Grafana notifier (rendered only when a bot token is defined)
- `cron` package in L6 runtime prerequisites (required for the Docker garbage-collection cron job)
- Non-root user-namespace compatibility for Postgres-family services (`user: "999:999"`), Node services tmpfs mounts with explicit uid/gid, and healthchecks sourcing credentials from the environment
- SOPS + age secrets management replacing the monolithic Ansible Vault: `community.sops` vars plugin (`ansible.cfg` `vars_plugins_enabled = host_group_vars,community.sops.sops`), `.sops.yaml` creation rules with per-file `encrypted_regex`, `secrets.sops.yml` + `managers/portainer.sops.yml`, and Makefile `sops-init`/`sops-encrypt`/`sops-edit`/`sops-view` targets mirroring the vault ones
- Manager variable confinement (N4): all `portainer_*` defaults moved to `inventory/group_vars/all/managers/portainer.yml`; the `--ask-vault-pass` flag retired from deploy targets (kept only on the six Tailscale trio consumers: deploy-hardening, deploy-compliance, reconnect-tailscale, deploy-local, nuke, provision-host)
- Documentation parity for the Compose-only deploy path: runbook "Deploy Path: Compose-only" section (deploy/verify/troubleshooting) + `public_net` condition for app compose files, ADR-07 L6 decoupling link, LAYER_BOUNDARIES `enable_portainer` references, and stale `apps/<name>/vars.yml` references removed (replaced by the operator-managed `.env` reality)

### Fixed

- Portainer role P0 fixes: deterministic Edge ID (`portainer_edge_id_resolved` now always equals `inventory_hostname` - the `portainer_edge_id`/`machine_id` chain is removed), a missing Edge key now fails the run with an assert naming the host and the `managers/portainer.sops.yml` fix (the silent debug skip is gone), and `portainer_edge_target_brain` is an explicit per-cluster hostname in `managers/portainer.yml` - the `groups['brain'][0]` fallback is removed from both group_vars and the role
- Dead secrets removed (zero consumers, design D3): `portainer_url`, `portainer_username`, `portainer_password`, `portainer_server_url`, and the vault copy of `observability_network_name` (redundant with the role default)
- Portainer version pin drift synced (VERSION_PINS.md): `2.39.3` → `2.39.5` to match `managers/portainer.yml`

### Fixed

- L1 kernel module blacklist: removed `vfat` (false-positive CM-7 finding on EFI-booted systems)
- L1 Universe repo source: check/enable/cleanup moved to the general dispatcher so it runs before any apt cache refresh (a stale amd64-URI deb822 source broke refreshes on ARM hosts under `any_errors_fatal`); mirror derived by host architecture (`l1_universe_uris`, `ports.ubuntu.com` for ARM), enable gated on the coverage check, stale amd64 deb822 source cleaned
- L3 observability pre-flight: base directory is now created before bind-mount targets (ENOENT on first run)
- L3 userns detection include: missing shared file restored and invalid Jinja filter replaced (`splitlines` → `split('\n')`)
- Backup role dispatcher: undefined-safe guards on all branches (no more crash when `backup_role_source` is unset)
- Backup timer discovery: corrected application profile path resolution
- Caddy pre-flight localhost `stat` no longer requires sudo on the control node
- Metabase compose: removed unsupported read-only rootfs (the official image entrypoint writes to `/etc` and `/app`) and added the capabilities required by its privilege drop
- N8N compose: writable cache tmpfs with uid/gid for the web and worker services
- MariaDB healthcheck: uses environment-sourced credentials (the image default probe ignores them)
- Uptime Kuma compose: removed read-only rootfs (overlayfs incompatibility under user-namespace remap)
- L2 compliance dispatcher: corrected duplicated role path segments and invalid `../nist_800_53` includes; user hardening no longer terminates the whole play when connecting as the automation user
- `deploy-compliance-nist80053` Makefile target now honors `ANSIBLE_LIMIT`
- `verify-observability` Makefile target passes vault/become flags and validates container health instead of host ports
- Documented one-time Grafana datasource UID migration for existing deployments
- bootstrap: derive SSH identity from the inventory (`ansible_user` per host, `ansible_ssh_private_key_file` in `all:vars`) instead of hardcoded root + `id_ed25519`; derived `ansible_become` for cloud images; fail-fast asserts with informative messages when the identity is missing or unreachable
- Lockdown deadlock: `playbooks/l2/lockdown.yml` no longer relies on a `set_fact` transition that `-e` extra vars overrode (extra-var precedence beats `set_fact`), leaving the closing tasks skipped on the first deploy. The closing play now ALWAYS runs: root SSH is disabled, `AllowUsers` is pinned to Tailscale CGNAT, the firewall DROP is applied, the bootstrap ACCEPT exception is removed (UFW rule / nftables line) and `/etc/tailscale-recover.lock` is created at the end of the same run - no more deadlocked pre-flight on the next `make deploy`
- Renamed the legacy bootstrap variable (prefixed from the previous nist-hardening-suite repository) to `bootstrap_mode`: a first-deploy "bootstrap gate" switch, NOT a NIST control. It only controls pre-flight gating and the rendering of the bootstrap ACCEPT exception (SSH from `controller_ip`); set it ONLY via `-e` (`make deploy-bootstrap`), never in a vars file
- `deploy-edge` Makefile target now passes `-e target_group=$(HOST)`: the L4 play defaults `hosts:` to the `muscle` group, so `HOST=brain-1` previously matched 0 hosts; corrected backend list to `caddy` (only implemented backend)
- Caddy WAF: removed the obsolete `SecRuleUpdateActionById 900000` directive from the detection-only branch of the Caddyfile templates (`Caddyfile.j2`, `Caddyfile.example.j2`). Rule 900000 no longer exists in OWASP CRS 4.x (the `REQUEST-900-EXCLUSION-RULES-BEFORE-CRS.conf` anchor rule was removed; only a commented example ships), so Coraza 3.7 failed directive compilation and the ingress container crash-looped on any `detection_only` route. Detection-only now emits only `SecRuleEngine DetectionOnly`; enforcement is unaffected (paranoia anchors are the active 9011xx rules)
- `deploy-portainer` Makefile target now passes `-e enable_portainer=true`: the L6 Portainer play is double-gated on `enable_portainer` (play `end_play` pre-task + role `when`, ADR-02), so the target silently no-op'ed unless the variable was set in group_vars. The target now materializes the intent; the conservative `enable_portainer: false` group_vars default stays for direct playbook runs (`make run PLAYBOOK=...`)

## v6.0.0-dev (2026-07-26)

### Initial Release (New Repository)

- Complete Ansible NIST 800-53 hardening suite (7 layers L0-L6)
- Debian 12 + Ubuntu 22.04, amd64 + arm64
- Tailscale ACL management with tag-based routing
- Caddy WAF v3.2.1 edge proxy
- Observability stack: VictoriaMetrics, Loki, Grafana
- Backup stack: Restic (DB + stack config)
- Molecule test suite with Docker driver
- Reference application profiles at apps/ (user-managed)

### Prior History

Prior development from v1.0.0 to v5.5.0 is maintained in the
[Miguel-DevOps/nist-hardening-suite](https://github.com/Miguel-DevOps/nist-hardening-suite) repository.
