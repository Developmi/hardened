#!/usr/bin/env python3
"""Print the services whose secret files are newer than their running container.

A Compose file secret is bind-mounted, and `up -d` does not recreate a service when only the
file content changed. The check is stateless (file mtime against container creation time), so a
rotation is not lost when the run that wrote the file failed before recreating the service.
Usage: stale-secret-services.py PROJECT_DIR PROJECT_NAME. Never prints a value.
"""
import json
import os
import subprocess
import sys
from datetime import datetime, timezone


def run(*argv):
    return subprocess.run(argv, check=True, capture_output=True, text=True).stdout


def created_epoch(cid):
    sec, _, frac = run("docker", "inspect", "-f", "{{.Created}}", cid).strip().rstrip("Z").partition(".")
    base = datetime.strptime(sec, "%Y-%m-%dT%H:%M:%S").replace(tzinfo=timezone.utc).timestamp()
    return base + float("0." + frac) if frac else base


def main(project_dir, project):
    base = ("docker", "compose", "--project-directory", project_dir, "-p", project)
    cfg = json.loads(run(*base, "config", "--format", "json"))
    files = {name: s.get("file") for name, s in (cfg.get("secrets") or {}).items()}
    stale = []
    for svc, spec in (cfg.get("services") or {}).items():
        paths = [files.get(s if isinstance(s, str) else s.get("source")) for s in spec.get("secrets") or []]
        paths = [p for p in paths if p and os.path.exists(p)]
        cids = run(*base, "ps", "-q", svc).split()
        if paths and any(os.stat(p).st_mtime > created_epoch(c) for c in cids for p in paths):
            stale.append(svc)
    print("\n".join(stale))


if __name__ == "__main__":
    main(*sys.argv[1:3])
