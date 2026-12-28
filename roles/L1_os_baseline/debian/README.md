# L1 OS Baseline - Debian

Shared task set for every supported Debian release. The dispatcher in `roles/L1_os_baseline/tasks/main.yml` picks it for Debian 12 and 13 and refuses anything else.

| Field           | Value                                    |
| --------------- | ---------------------------------------- |
| Status          | `supported`                              |
| Releases        | Debian 12 (bookworm), Debian 13 (trixie) |
| Tested in CI    | Molecule L1 scenario, both releases      |
| Package manager | apt                                      |

## Release differences

Differences between releases are conditionals, not folders:

- Debian 13: a stale CrowdSec trixie repository entry is removed before the apt cache refresh (`general/tasks/apt_refresh.yml`).
- The apt source suite comes from the `distribution_release` fact (`general/tasks/apt_sources.yml`).

## Dependencies

- `general/tasks/` - apt_refresh, packages, hostname, timezone_locale
- `roles/L1_os_baseline/defaults/main.yml` - l1_apt_lock_timeout, l1_file_mode
- `roles/L1_os_baseline/debian/vars/main.yml` - kernel module blacklist
