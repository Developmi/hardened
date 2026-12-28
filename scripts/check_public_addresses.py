#!/usr/bin/env python3
"""Fail when a tracked file carries a bare IPv4 address that could belong to a real host.

Allowed: loopback, private, link-local and documentation ranges, the first /24 of the
Tailscale range (placeholders), CIDR ranges (not hosts), version-like strings in files that
only pin versions, and the few placeholder values listed below. Everything else must be
replaced with a documentation address (192.0.2.0/24, 198.51.100.0/24, 203.0.113.0/24).
The check never reads private inventories, so it cannot list real addresses.
"""
import ipaddress
import re
import subprocess
import sys
from pathlib import Path

IPV4 = re.compile(r"(?<![\w.])(?:(?:25[0-5]|2[0-4]\d|1?\d?\d)\.){3}(?:25[0-5]|2[0-4]\d|1?\d?\d)(?![\w.]*\w)(?!/\d)")
SAFE_NETS = [ipaddress.ip_network(n) for n in (
    "0.0.0.0/8", "10.0.0.0/8", "127.0.0.0/8", "169.254.0.0/16", "172.16.0.0/12", "192.168.0.0/16",
    "192.0.2.0/24", "198.51.100.0/24", "203.0.113.0/24", "100.64.0.0/24", "255.0.0.0/8",
)]
# Placeholders, public resolvers and pinned versions that are not hosts.
SAFE_VALUES = {"1.1.1.1", "1.0.0.1", "8.8.8.8", "8.8.4.4", "9.9.9.9", "1.2.3.4", "100.101.102.103",
               "26.9.19.9", "26.3.17.56", "172.80.0.0", "172.0.0.0"}
SKIP_FILES = {"uv.lock", "CHANGELOG.md", ".secrets.baseline", "docs/operations/VERSION_PINS.md",
              "docs/operations/COMPATIBILITY_MATRIX.md", "tests/public-addresses/run.sh"}
SKIP_PREFIXES = ("vex/", "docs/assets/", "molecule/L4_networking/golden/")  # Cloudflare ranges, binaries


def main(root: Path) -> int:
    files = subprocess.run(["git", "-C", str(root), "ls-files", "-z"], capture_output=True, check=True).stdout
    bad = 0
    for rel in files.decode().split("\0"):
        if not rel or rel in SKIP_FILES or rel.startswith(SKIP_PREFIXES):
            continue
        try:
            text = (root / rel).read_text(encoding="utf-8")
        except (UnicodeDecodeError, FileNotFoundError, IsADirectoryError):
            continue
        for n, line in enumerate(text.splitlines(), 1):
            for m in IPV4.finditer(line):
                value = m.group(0)
                if value in SAFE_VALUES or any(len(p) > 1 and p[0] == "0" for p in value.split(".")):
                    continue
                if any(ipaddress.ip_address(value) in net for net in SAFE_NETS):
                    continue
                print(f"{rel}:{n}: bare address outside the placeholder ranges; use a documentation address")
                bad += 1
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main(Path(sys.argv[1] if len(sys.argv) > 1 else ".").resolve()))
