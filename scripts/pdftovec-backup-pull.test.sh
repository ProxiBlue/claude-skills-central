#!/usr/bin/env bash
# Offline tests for pdftovec-backup-pull.py: a local folder stands in for the droplet.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPT="$HERE/pdftovec-backup-pull.py"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
pass=0; fail=0
ok()  { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; }

make_copy() { # <tier> <stamp> <rows>
  mkdir -p "$T/src/$1"
  python3 - "$T/src/$1/pdftovec-$2.sqlite.gz" "$3" <<'PY'
import gzip, sqlite3, sys, tempfile, os
target, rows = sys.argv[1], int(sys.argv[2])
fd, db = tempfile.mkstemp(); os.close(fd)
con = sqlite3.connect(db)
con.execute("CREATE TABLE users (id INTEGER PRIMARY KEY, email TEXT)")
con.execute("CREATE TABLE jobs (id INTEGER PRIMARY KEY)")
con.executemany("INSERT INTO users (email) VALUES (?)", [(f"u{i}@example.test",) for i in range(rows)])
con.commit(); con.close()
with open(db, "rb") as raw, gzip.open(target, "wb") as out:
    out.write(raw.read())
os.unlink(db)
PY
}
run() { # env... -> exit code
  env PDFTOVEC_BACKUP_SOURCE="$T/src/" PDFTOVEC_BACKUP_DEST="$T/dest" PDFTOVEC_BACKUP_LOG="$T/log.jsonl" \
      PDFTOVEC_BACKUP_NOW="$(date -u -d '2026-12-08 10:00' +%s)" "$@" python3 "$SCRIPT" > "$T/out" 2>&1
}

make_copy daily 20261207-0920 100
make_copy daily 20261208-0920 101
make_copy weekly 20261206-0940 99
make_copy weekly hourly-junk 1 2>/dev/null; rm -f "$T/src/weekly/pdftovec-hourly-junk.sqlite.gz"
touch "$T/src/daily/not-a-backup.txt"

run; rc=$?
[ $rc -eq 0 ] && ok "fresh copies pass" || { bad "fresh copies pass (rc=$rc)"; cat "$T/out"; }
[ -f "$T/dest/daily/pdftovec-20261208-0920.sqlite.gz" ] && ok "daily pulled" || bad "daily pulled"
[ -f "$T/dest/weekly/pdftovec-20261206-0940.sqlite.gz" ] && ok "weekly pulled" || bad "weekly pulled"
[ ! -e "$T/dest/daily/not-a-backup.txt" ] && ok "only backup files pulled" || bad "only backup files pulled"
[ "$(stat -c %a "$T/dest/daily")" = 700 ] && ok "dest folder mode 700" || bad "dest folder mode 700"
[ "$(stat -c %a "$T/dest/daily/pdftovec-20261208-0920.sqlite.gz")" = 600 ] && ok "copies mode 600" || bad "copies mode 600"
grep -q '"tested": "pdftovec-20261208-0920.sqlite.gz"' "$T/log.jsonl" && ok "newest daily restore-tested" || bad "newest daily restore-tested"
ls -A "$T/dest" | grep -q '^.restore-test-' && bad "temp restore dir left behind" || ok "temp restore dir removed"

# The droplet prunes an old daily: the home copy keeps it.
rm "$T/src/daily/pdftovec-20261207-0920.sqlite.gz"
run; [ -f "$T/dest/daily/pdftovec-20261207-0920.sqlite.gz" ] && ok "home keeps copies the droplet pruned" || bad "home keeps copies the droplet pruned"

# Home retention.
run KEEP_DAILY=1; [ "$(ls "$T/dest/daily" | wc -l)" = 1 ] && ok "KEEP_DAILY prunes home copies" || bad "KEEP_DAILY prunes home copies"

# Stale: newest daily 3 days old.
run PDFTOVEC_BACKUP_NOW="$(date -u -d '2026-12-11 10:00' +%s)"; rc=$?
[ $rc -eq 1 ] && grep -q 'h old' "$T/out" && ok "stale daily fails" || bad "stale daily fails (rc=$rc)"

# Table lost most of its rows.
make_copy daily 20261208-0930 10
run; rc=$?
[ $rc -eq 1 ] && grep -q 'users shrank' "$T/out" && ok "big row loss fails" || { bad "big row loss fails (rc=$rc)"; cat "$T/out"; }
rm "$T/src/daily/pdftovec-20261208-0930.sqlite.gz" "$T/dest/daily/pdftovec-20261208-0930.sqlite.gz"

# Corrupt newest copy.
printf 'not gzip' > "$T/src/daily/pdftovec-20261208-0940.sqlite.gz"
run; rc=$?
[ $rc -eq 1 ] && ok "corrupt copy fails" || { bad "corrupt copy fails (rc=$rc)"; cat "$T/out"; }
rm "$T/src/daily/pdftovec-20261208-0940.sqlite.gz" "$T/dest/daily/pdftovec-20261208-0940.sqlite.gz"

# Unreachable source.
run PDFTOVEC_BACKUP_SOURCE="$T/missing/"; rc=$?
[ $rc -eq 1 ] && grep -q 'rsync daily' "$T/out" && ok "unreachable source fails" || bad "unreachable source fails (rc=$rc)"

echo "$pass passed, $fail failed"
[ $fail -eq 0 ]
