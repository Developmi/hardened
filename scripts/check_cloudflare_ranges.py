#!/usr/bin/env python3
"""Compare inventory/group_vars/all/cloudflare.yml with Cloudflare's official lists.

Exit 0 when they match, 1 with the added and removed ranges otherwise. Network access:
run it before a release and after Cloudflare announces a change; it is not part of `make lint`.
"""
import re
import sys
import urllib.request
from pathlib import Path

URLS = ("https://www.cloudflare.com/ips-v4", "https://www.cloudflare.com/ips-v6")
FILE = Path(__file__).resolve().parent.parent / "inventory/group_vars/all/cloudflare.yml"

official = set()
for url in URLS:
    with urllib.request.urlopen(url, timeout=20) as r:  # noqa: S310 - fixed https URLs
        official |= {l.strip() for l in r.read().decode().splitlines() if l.strip()}
ours = set(re.findall(r"^\s+- (\S+)$", FILE.read_text(), re.M))
added, removed = sorted(official - ours), sorted(ours - official)
if not added and not removed:
    print(f"cloudflare ranges up to date ({len(ours)} entries)")
    sys.exit(0)
print("cloudflare.yml is out of date")
for r in added:
    print(f"  missing: {r}")
for r in removed:
    print(f"  stale:   {r}")
sys.exit(1)
