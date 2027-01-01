---
title: Operator options and operating practices
type: Guide
owner: maintainers
audience: operators
status: active
---

# Operator options and operating practices

Every option below is **off by default or keeps the previous behaviour**. Set them in your private inventory.

## Edge rate limit

| Option                                | Default         | Effect                                                                                                                                                                                                                                                                 |
| ------------------------------------- | --------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `rate_limit.exclude_paths` (per site) | none            | `GET`/`HEAD` requests to these static paths skip the limit. Any other method, and any other path, stays limited.                                                                                                                                                       |
| `caddy_rate_limit_key`                | `{remote_host}` | Key of the shared limit snippet. Behind Cloudflare use `{client_ip}` together with `caddy_client_ip_headers: [CF-Connecting-IP]`, otherwise every visitor shares the bucket of the proxy. A notice is printed when a site uses `tls_client_auth` with the default key. |
| `caddy_expected_underscore_headers`   | `[]`            | Header names with underscores Caddy accepts (`x_api_key`).                                                                                                                                                                                                             |

`exclude_paths` accepts a folder prefix (`/assets/*`) or one exact file (`/favicon.ico`). Extension patterns such as `*.js` are refused on purpose: appending `.js` to a dynamic route would skip the limit. Encoded dots, slashes and doubled slashes are never treated as static.

Sites that do not set `tls_client_auth`, `csp`, `referrer_policy` or `permissions_policy` get a notice on every deploy (the edge baseline still applies). An app that frames its own pages needs `x_frame_options: SAMEORIGIN`.

## Backups

- **Daily summary** (`backup_summary_enabled: false`): one message per day at `backup_summary_time`, built from the restic repository, not from exit codes. Each item shows the time, size and change of its latest snapshot; a database saved by two tiers is one entry. `MISSING` when no snapshot is newer than `backup_summary_max_age_hours`, a zero size or a full repository (`backup_summary_limit_gb`) is a failure, a large drop (`backup_summary_drop_pct`) a warning. The first line says OK or FAILURE. Failure alerts stay immediate and unchanged. A failed computation or delivery is logged at error level and the unit fails; if a day passes without a summary, treat that as an alert.
- **Pull and backups exclude each other**: backups take a shared lock (`backup_pull_lock_file`), the apps pull takes it exclusively and never waits. A pull that meets a running backup skips that round (exit 0) and the next timer run retries; a backup waits up to `backup_lock_wait_seconds` for a running pull and then fails loudly. Backups never block each other, and the kernel releases the lock with a dead process. A manual pull uses the same script, so the same rules apply.

## Host

- `docker_prune_enabled`, `docker_prune_hour`, `docker_prune_weekday`, `docker_prune_until`: the weekly image cleanup. Turn it off when you keep images for fast rollback.
- `unattended_reboot_enabled: false`, `unattended_reboot_time`: automatic reboot window for updates that need one. Whatever you choose, a pending reboot is reported on every run.
- `caddy_ghcr_login: true`: set `false` when the edge image is public, so no token is needed.
- `/usr/local/sbin/container-drift-check` (read-only): reads `NoNewPrivs` and `CapEff` from the process itself (`docker inspect` does not show the daemon default), plus the read-only root and dropped capabilities, and lists containers created before the container runtime was updated. Recreate those in a quiet window with `docker compose up -d --force-recreate <service>`; nothing is recreated automatically. `DRIFT_ALLOW="name ..."` lists containers allowed to deviate.

## Observability

- `observability_remote_loki_url` (https only, empty = off): a second log destination outside the host. Logs kept only on the host can be erased with it after a compromise. Optional basic auth: the password reaches Alloy through its environment, never the config file.
- Without `observability_telegram_bot_token` alerts fire inside Grafana and reach nobody; every deploy says so.

## Practices (decisions stay per server)

- **Put an access gate in front of admin panels before turning the WAF to blocking.** A panel that is not public should sit behind Cloudflare Access (or the tailnet) first; the WAF in blocking mode then only has to cope with legitimate sessions.
- **Custom WAF rules per app** for endpoints the core rule set does not know (webhooks, file uploads, API paths): use `waf_extra_directives` on the site, run it in detection mode first, read the audit log, then enforce.
- **Weekly review**: check the pinned versions and the upstream advisories of everything exposed, and scan the images with Trivy when they are deployed (`make scan-base`).
