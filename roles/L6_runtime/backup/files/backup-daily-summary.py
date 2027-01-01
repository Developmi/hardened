#!/usr/bin/env python3
"""Daily backup summary, built from the restic repository (never from unit exit codes).

One message per run over the Telegram bot the failure alerts already use. The first line says OK or FAILURE.
Every expected backup is listed with its time, size and change against the previous snapshot; a backup
without a recent snapshot is MISSING, a zero size is a failure, a large drop is a warning. The repository
size is compared with its limit. Read-only against the repository: every restic call uses --no-lock, so a
running backup, prune or check is never disturbed. The message carries app names, sizes and times only.
A failure to compute or to send is logged at error level and ends the run non-zero.

Settings come from the environment (EnvironmentFile of the unit): RESTIC_* and AWS_* for the repository,
TELEGRAM_BOT_TOKEN and TELEGRAM_CHAT_ID for delivery, BACKUP_SUMMARY_MAX_AGE_HOURS, BACKUP_SUMMARY_DROP_PCT,
BACKUP_SUMMARY_LIMIT_GB, BACKUP_SUMMARY_EXTRA_TAGS, TELEGRAM_API_BASE (tests only).
"""
import datetime as dt
import json
import os
import socket
import subprocess
import sys
import urllib.parse
import urllib.request

ENV = os.environ


def log_error(text):
    print(f"backup-daily-summary: ERROR: {text}", file=sys.stderr)
    try:
        subprocess.run(["logger", "-p", "user.err", "-t", "hardened-backup", f"daily summary: {text}"],
                       check=False, timeout=10)
    except (OSError, subprocess.SubprocessError):
        pass


def run(argv):
    out = subprocess.run(argv, capture_output=True, text=True, timeout=600, check=False)
    if out.returncode != 0:
        raise RuntimeError(f"{argv[0]} {argv[1]} failed with exit code {out.returncode}")
    return out.stdout


def human(n):
    for unit in ("B", "KiB", "MiB", "GiB", "TiB"):
        if n < 1024 or unit == "TiB":
            return f"{n:.0f} {unit}" if unit == "B" else f"{n:.1f} {unit}"
        n /= 1024


SOURCES = ("tier1", "db", "volume")


def timer_items():
    """Items with a per-item engine timer on this host, plus any configured extra item."""
    items = []
    for line in run(["systemctl", "list-unit-files", "backup-engine-*.timer", "--no-legend"]).splitlines():
        name = line.split()[0] if line.split() else ""
        if name.startswith("backup-engine-") and name.endswith(".timer"):
            items.append(name[len("backup-engine-"):-len(".timer")])
    return sorted(set(items + ENV.get("BACKUP_SUMMARY_EXTRA_TAGS", "").split()))


def parse_time(text):
    base = text.split(".")[0].rstrip("Z").split("+")[0]
    return dt.datetime.strptime(base, "%Y-%m-%dT%H:%M:%S").replace(tzinfo=dt.timezone.utc)


def classify(snap):
    """(item, source) of a snapshot: the source tier (tier1, db, volume) and the item it protects.

    The same database can be saved twice (a tier-wide run and its own per-item profile); both land
    under the same item so the summary shows one entry per item.
    """
    tags = snap.get("tags") or []
    source = next((t for t in tags if t in SOURCES), None)
    rest = [t for t in tags if t not in SOURCES and t not in ENGINES]
    return (rest[-1] if rest else None), source


ENGINES = {"postgresql", "mysql", "sqlite", "clickhouse", "valkey", "redis"}


def entry(label, group, now, max_age, drop_pct):
    """One line fragment and its verdict (ok, warn, fail) for the snapshots of one (item, source)."""
    group.sort(key=lambda s: s["time"])
    last = group[-1]
    when = parse_time(last["time"])
    age_h = (now - when).total_seconds() / 3600
    stamp = when.strftime("%m-%d %H:%M")
    size = (last.get("summary") or {}).get("total_bytes_processed")
    if age_h > max_age:
        return f"{label} MISSING (last {stamp} UTC, {age_h:.0f} h ago)", "fail"
    if size is None:
        return f"{label} {stamp} UTC, size not reported", "ok"
    if size == 0:
        return f"{label} {stamp} UTC, ZERO size", "fail"
    change, verdict = "", "ok"
    prev = (group[-2].get("summary") or {}).get("total_bytes_processed") or 0 if len(group) > 1 else 0
    if prev > 0:
        pct = (size - prev) * 100 / prev
        change = f", {pct:+.0f}% vs previous"
        if pct <= -drop_pct:
            change += " LARGE DROP"
            verdict = "warn"
    return f"{label} {stamp} UTC, {human(size)}{change}", verdict


def build():
    now = dt.datetime.now(dt.timezone.utc)
    max_age = float(ENV.get("BACKUP_SUMMARY_MAX_AGE_HOURS", "26"))
    drop_pct = float(ENV.get("BACKUP_SUMMARY_DROP_PCT", "50"))
    limit_gb = float(ENV.get("BACKUP_SUMMARY_LIMIT_GB", "10"))
    history_h = float(ENV.get("BACKUP_SUMMARY_HISTORY_DAYS", "7")) * 24
    host = socket.gethostname().split(".")[0]
    snaps = json.loads(run(["restic", "snapshots", "--no-lock", "--json", "--host", host]) or "[]")
    groups = {}
    for s in snaps:
        item, source = classify(s)
        if item and source:
            groups.setdefault(item, {}).setdefault(source, []).append(s)
    # An item stays expected while it has a snapshot inside the history window or a timer of its own.
    for item in list(groups):
        recent = any((now - parse_time(s["time"])).total_seconds() / 3600 <= history_h
                     for g in groups[item].values() for s in g)
        if not recent and item not in timer_items():
            del groups[item]
    for item in timer_items():
        groups.setdefault(item, {})
    lines, failures, warnings = [], 0, 0
    for item in sorted(groups):
        parts, verdicts = [], []
        for source in SOURCES:
            if source in groups[item]:
                text, verdict = entry(source, groups[item][source], now, max_age, drop_pct)
                parts.append(text)
                verdicts.append(verdict)
        if not parts:
            parts, verdicts = ["MISSING (no snapshot)"], ["fail"]
        icon = "❌" if "fail" in verdicts else "⚠️" if "warn" in verdicts else "✅"
        failures += "fail" in verdicts
        warnings += "fail" not in verdicts and "warn" in verdicts
        lines.append(f"{icon} {item}: " + "; ".join(parts))
    total = json.loads(run(["restic", "stats", "--no-lock", "--mode", "raw-data", "--json"]))["total_size"]
    used = total / (limit_gb * 1e9) * 100
    if used >= 100:
        lines.append(f"❌ repository: {human(total)} of {limit_gb:g} GB ({used:.0f}%), LIMIT REACHED")
        failures += 1
    elif used >= 80:
        lines.append(f"⚠️ repository: {human(total)} of {limit_gb:g} GB ({used:.0f}%), nearly full")
        warnings += 1
    else:
        lines.append(f"☁️ repository: {human(total)} of {limit_gb:g} GB ({used:.0f}%)")
    day = now.strftime("%Y-%m-%d")
    count = len(groups)
    if failures:
        head = f"❌ BACKUP FAILURE on {host} ({day}): {failures} problem(s) in {count} item(s), {warnings} warning(s)"
    else:
        head = f"✅ BACKUP OK on {host} ({day}): {count} item(s)" + (f", {warnings} warning(s)" if warnings else "")
    return "\n".join([head] + lines)


def send(text):
    base = ENV.get("TELEGRAM_API_BASE", "https://api.telegram.org")
    url = f"{base}/bot{ENV['TELEGRAM_BOT_TOKEN']}/sendMessage"
    data = urllib.parse.urlencode({"chat_id": ENV["TELEGRAM_CHAT_ID"], "text": text}).encode()
    with urllib.request.urlopen(urllib.request.Request(url, data=data), timeout=20) as r:  # noqa: S310
        if r.status != 200:
            raise RuntimeError(f"Telegram answered HTTP {r.status}")


def main():
    try:
        text = build()
        computed = True
    except Exception as exc:  # any failure to compute must be visible, never a silent day
        log_error(f"could not compute the summary: {type(exc).__name__}: {exc}")
        text = (f"❌ BACKUP FAILURE on {socket.gethostname().split('.')[0]}: "
                "the daily summary could not be computed (see the journal)")
        computed = False
    try:
        send(text)
    except Exception as exc:
        log_error(f"could not send the summary: {type(exc).__name__}")
        return 1
    return 0 if computed else 1


if __name__ == "__main__":
    sys.exit(main())
