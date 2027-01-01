#!/usr/bin/env bash
# Self-test for the daily backup summary: built from restic snapshots (stand-in restic, systemctl and a local
# Telegram endpoint), OK vs FAILURE on the first line, a missing snapshot, a zero size, a large drop, one entry per
# item when two tiers save the same database, the repository size against its limit, read-only restic calls,
# no secret in the message, and a failure to compute or send is logged and ends non-zero.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
WORK="$(mktemp -d)"
SRV=""
trap '[ -n "$SRV" ] && kill "$SRV" 2>/dev/null; rm -rf "$WORK"' EXIT
fail=0
check() { local d="$1"; shift; if "$@"; then echo "ok: $d"; else echo "FAIL: $d"; fail=1; fi; }
SCRIPT="$ROOT/roles/L6_runtime/backup/files/backup-daily-summary.py"
mkdir -p "$WORK/bin"

# Stand-ins: restic answers from fixtures and records every call; systemctl lists the per-item timers; logger records.
cat >"$WORK/bin/restic" <<STUB
#!/bin/sh
echo "\$*" >>"$WORK/restic.log"
[ -f "$WORK/restic.fail" ] && exit 1
case "\$1" in
  snapshots) cat "$WORK/snapshots.json" ;;
  stats) echo "{\"total_size\": \$(cat "$WORK/repo.size")}" ;;
  *) exit 2 ;;
esac
STUB
cat >"$WORK/bin/systemctl" <<STUB
#!/bin/sh
case "\$2" in
  'backup-engine-*.timer') cat "$WORK/timers.txt" ;;
  backup-tier1.timer) echo "backup-tier1.timer enabled enabled" ;;
esac
STUB
cat >"$WORK/bin/logger" <<STUB
#!/bin/sh
echo "\$*" >>"$WORK/logger.log"
STUB
chmod +x "$WORK/bin"/*
# A local stand-in for the Telegram API that stores every message it receives.
cat >"$WORK/srv.py" <<'PY'
import http.server, sys, urllib.parse
out = sys.argv[1]
class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = self.rfile.read(int(self.headers["Content-Length"])).decode()
        open(out, "a").write(urllib.parse.parse_qs(body)["text"][0] + "\n====\n")
        self.send_response(200); self.end_headers(); self.wfile.write(b"{}")
    def log_message(self, *a): pass
s = http.server.HTTPServer(("127.0.0.1", 0), H)
open(out + ".port", "w").write(str(s.server_port))
s.serve_forever()
PY
python3 -I "$WORK/srv.py" "$WORK/msg.txt" & SRV=$!
for _ in $(seq 50); do [ -f "$WORK/msg.txt.port" ] && break; sleep 0.1; done
PORT="$(cat "$WORK/msg.txt.port")"

HOSTN="$(hostname -s)"
ts() { date -u -d "$1" +%Y-%m-%dT%H:%M:%S.123456789Z; }
snap() { # snap <tags json> <bytes> <time expr>
  printf '{"time":"%s","hostname":"%s","tags":%s,"summary":{"total_bytes_processed":%s}}' "$(ts "$3")" "$HOSTN" "$1" "$2"; }
run() {
  : >"$WORK/msg.txt"; : >"$WORK/logger.log"; : >"$WORK/restic.log"
  env -i PATH="$WORK/bin:/usr/bin:/bin" TELEGRAM_BOT_TOKEN=SECRETTOKEN123 TELEGRAM_CHAT_ID=42 \
    RESTIC_PASSWORD=SECRETPASS TELEGRAM_API_BASE="http://127.0.0.1:${PORT}" "$@" python3 -I "$SCRIPT" 2>"$WORK/err.txt"
}
printf 'backup-engine-app-db.timer enabled enabled\nbackup-engine-app-files.timer enabled enabled\n' >"$WORK/timers.txt"
echo 1200000000 >"$WORK/repo.size"

good() { echo "[$(snap '["tier1","postgresql","app-db"]' 5000 '1 hour ago'),$(snap '["tier1","postgresql","app-db"]' 5000 '25 hours ago'),\
$(snap '["db","postgresql","app-db"]' 5100 '30 minutes ago'),$(snap '["volume","app-files"]' 90000 '20 minutes ago'),$(snap '["volume","app-files"]' 90000 '25 hours ago')]"; }

# 1. Good case.
good >"$WORK/snapshots.json"; run; rc=$?
check "good case exits 0" test $rc -eq 0
check "first line says OK" bash -c "head -1 '$WORK/msg.txt' | grep -q 'BACKUP OK'"
check "a database saved twice is one entry" bash -c "[ \"\$(grep -c '^✅ app-db' '$WORK/msg.txt')\" = 1 ] && grep '^✅ app-db' '$WORK/msg.txt' | grep -q 'tier1.*db'"
check "shows the change against the previous snapshot" grep -q '+0% vs previous' "$WORK/msg.txt"
check "shows the repository size against the limit" grep -q 'repository: 1.1 GiB of 10 GB (12%)' "$WORK/msg.txt"
check "never contains a secret" bash -c "! grep -q 'SECRET' '$WORK/msg.txt'"
check "every restic call is read-only and lock-free" bash -c "! grep -v -e '^snapshots .*--no-lock' -e '^stats .*--no-lock' '$WORK/restic.log' | grep -q ."

# 2. A missing item (timer without any snapshot).
printf 'backup-engine-app-db.timer enabled enabled\nbackup-engine-app-files.timer enabled enabled\nbackup-engine-ghost.timer enabled enabled\n' >"$WORK/timers.txt"
good >"$WORK/snapshots.json"; run
check "missing snapshot is a FAILURE on the first line" bash -c "head -1 '$WORK/msg.txt' | grep -q 'BACKUP FAILURE'"
check "the missing item is named" grep -q 'ghost.*MISSING' "$WORK/msg.txt"
# 2b. A stale snapshot is missing too.
printf 'backup-engine-app-db.timer enabled enabled\nbackup-engine-app-files.timer enabled enabled\n' >"$WORK/timers.txt"
echo "[$(snap '["db","postgresql","app-db"]' 5100 '3 days ago'),$(snap '["volume","app-files"]' 90000 '20 minutes ago')]" >"$WORK/snapshots.json"; run
check "stale snapshot is MISSING" grep -q 'app-db.*MISSING' "$WORK/msg.txt"

# 3. Zero size.
echo "[$(snap '["db","postgresql","app-db"]' 0 '1 hour ago'),$(snap '["volume","app-files"]' 90000 '20 minutes ago')]" >"$WORK/snapshots.json"; run
check "zero size is a FAILURE" bash -c "head -1 '$WORK/msg.txt' | grep -q 'BACKUP FAILURE' && grep -q 'ZERO size' '$WORK/msg.txt'"

# 4. Large drop is a warning, still OK.
echo "[$(snap '["db","postgresql","app-db"]' 1000 '1 hour ago'),$(snap '["db","postgresql","app-db"]' 5000 '25 hours ago'),$(snap '["volume","app-files"]' 90000 '20 minutes ago')]" >"$WORK/snapshots.json"; run
check "large drop warns on an OK run" bash -c "head -1 '$WORK/msg.txt' | grep -q 'BACKUP OK' && grep -q 'LARGE DROP' '$WORK/msg.txt' && head -1 '$WORK/msg.txt' | grep -q '1 warning'"

# 5. Repository over its limit.
good >"$WORK/snapshots.json"; echo 11000000000 >"$WORK/repo.size"; run
check "repository over the limit is a FAILURE" bash -c "head -1 '$WORK/msg.txt' | grep -q 'BACKUP FAILURE' && grep -q 'LIMIT REACHED' '$WORK/msg.txt'"
echo 8500000000 >"$WORK/repo.size"; run BACKUP_SUMMARY_LIMIT_GB=10
check "repository near the limit warns" grep -q 'nearly full' "$WORK/msg.txt"
echo 1200000000 >"$WORK/repo.size"

# 6. Failure to compute: logged, a FAILURE message still goes out, exit non-zero.
touch "$WORK/restic.fail"; run; rc=$?
check "compute failure exits non-zero" test $rc -ne 0
check "compute failure is logged as an error" grep -q 'could not compute' "$WORK/logger.log"
check "compute failure still alerts" grep -q 'BACKUP FAILURE' "$WORK/msg.txt"
rm -f "$WORK/restic.fail"
# 7. Failure to send: logged, exit non-zero.
good >"$WORK/snapshots.json"; run TELEGRAM_API_BASE=http://127.0.0.1:1; rc=$?
check "send failure exits non-zero" test $rc -ne 0
check "send failure is logged as an error" grep -q 'could not send' "$WORK/logger.log"
check "the token is never logged" bash -c "! grep -q SECRET '$WORK/logger.log' '$WORK/err.txt'"
exit $fail
