# L1 OS Baseline - Ubuntu

Shared task set for every supported Ubuntu release. The dispatcher in `roles/L1_os_baseline/tasks/main.yml` picks it for the versions in `l1_supported_ubuntu_versions` (22.04, 24.04, 26.04) and refuses anything else.

| Field           | Value                                                 |
| --------------- | ----------------------------------------------------- |
| Status          | `supported`                                           |
| Releases        | Ubuntu 22.04 (jammy), 24.04 (noble), 26.04 (resolute) |
| Tested in CI    | Molecule L1 scenario, all three releases              |
| Package manager | apt                                                   |

## Key differences from other variants

- **Universe repo enabled**: adds `universe` apt source for additional packages; normalization runs in `general/tasks/apt_sources.yml` before any apt cache refresh, mirror derived by host architecture (`ports.ubuntu.com` for ARM, `archive.ubuntu.com` for amd64)
- **security packages**: nftables, apt-listchanges, needrestart, unattended-upgrades, apparmor-profiles, apparmor-utils
- **nftables**: package installed but service NOT enabled (L2 responsibility)
- **Release differences**: apt sources are classic one-line entries on jammy and deb822 stanzas on noble and later; the normalization handles both (`general/tasks/apt_sources.yml`)

## Dependencies

- `general/tasks/` - apt_refresh, packages, hostname, timezone_locale
- `roles/L1_os_baseline/defaults/main.yml` - l1_apt_lock_timeout, l1_file_mode
- `roles/L1_os_baseline/vars/main.yml` - OS-specific kernel, blacklist, and pinned pkg vars
