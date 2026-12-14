#!/usr/bin/env bash
# Tests for backup-offsite.sh (+ the books wrappers and monitor.sh all-backup).
# Run: bash scripts/backup-offsite.test.sh
#
# Every case runs a COPY of the script in a throwaway HOME with stub
# openssl/rclone first on PATH — never the real remote, config or passphrase.
# OFFSITE_SH / MONITOR_SH point the suite at a candidate copy (e.g. *.new)
# before it replaces the live script.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OFFSITE_SH="${OFFSITE_SH:-$HERE/backup-offsite.sh}"
BOOKS_SH="${BOOKS_SH:-$HERE/books-offsite.sh}"
MONITOR_SH="${MONITOR_SH:-$HERE/monitor.sh}"
BOOKS_STATUS_SH="${BOOKS_STATUS_SH:-$HERE/books-backup-status.sh}"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/backup-offsite-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
PASS=0; FAIL=0

write_stubs() {
  cat > "$T/bin/openssl" <<'EOF'
#!/bin/bash
echo "openssl $*" >> "$CALLS"
out=""
while [ $# -gt 0 ]; do [ "$1" = -out ] && out="$2"; shift; done
echo ciphertext > "$out"
EOF
  cat > "$T/bin/rclone" <<'EOF'
#!/bin/bash
echo "rclone $*" >> "$CALLS"
case "$1" in
  copy) basename "$2" >> "$REMOTE_LS" ;;
  lsf) inc=""
       while [ $# -gt 0 ]; do [ "$1" = --include ] && inc="$2"; shift; done
       while IFS= read -r f; do [[ $f == $inc ]] && echo "$f"; done < "$REMOTE_LS" ;;
  deletefile) grep -vxF -- "${2##*/}" "$REMOTE_LS" > "$REMOTE_LS.tmp"; mv "$REMOTE_LS.tmp" "$REMOTE_LS" ;;
  size) echo '{"count":2,"bytes":42}' ;;
esac
exit 0
EOF
  chmod +x "$T/bin/openssl" "$T/bin/rclone"
}

sandbox() { # fresh HOME with stubs + a copy of the scripts under test
  T="$(mktemp -d "$WORK/case.XXXXXX")"
  mkdir -p "$T/bin" "$T/scripts" "$T/.config"
  CALLS="$T/calls"; : > "$CALLS"
  REMOTE_LS="$T/remote-ls"; : > "$REMOTE_LS"
  write_stubs
  cp "$OFFSITE_SH" "$T/scripts/backup-offsite.sh"
  [ -f "$BOOKS_SH" ] && cp "$BOOKS_SH" "$T/scripts/books-offsite.sh"
  [ -f "$BOOKS_STATUS_SH" ] && cp "$BOOKS_STATUS_SH" "$T/scripts/books-backup-status.sh"
}

books_sandbox() { # sandbox holding nightly books bundles + BOTH offsite configs
  sandbox
  BK="$T/workspace/proxiblue/billing/storage/books-backups"; mkdir -p "$BK"
  printf 'RCLONE_REMOTE="b2:test/graphiti"\nOFFSITE_RETENTION=14\n' > "$T/.config/graphiti-offsite.env"
  echo graphiti-secret > "$T/.config/graphiti-offsite-passphrase"
  printf 'RCLONE_REMOTE="b2:test/bigcapital"\nOFFSITE_RETENTION=2\n' > "$T/.config/books-offsite.env"
  echo books-secret > "$T/.config/books-offsite-passphrase"
  aged "$BK/books-2026-12-09.tar.gz" '2 days ago' older
  aged "$BK/books-2026-12-10.tar.gz" '1 hour ago' newest
  aged "$BK/billing-db.sqlite" '1 minute ago' snapshot
  aged "$BK/graphiti-2026-12-11.dump" '1 minute ago' not-books
}

run() { # run <script in sandbox> [args] — no inherited overrides leak in
  OUT=$(env -u BACKUP_DIR -u DUMP_GLOB -u ENC_GLOB -u OFFSITE_CFG \
          -u OFFSITE_PASSPHRASE_FILE -u RCLONE \
          HOME="$T" PATH="$T/bin:$PATH" CALLS="$CALLS" REMOTE_LS="$REMOTE_LS" \
          bash "$T/scripts/$1" "${@:2}" 2>&1); RC=$?
}

aged() { # aged <file> <touch -d spec> <content>
  echo "$3" > "$1"; touch -d "$2" "$1"
}

job_stub() { # job_stub <path> <job name> <rc> — records that the job ran
  mkdir -p "$(dirname "$1")"
  printf '#!/bin/bash\necho "job %s" >> "$CALLS"\nexit %s\n' "$2" "$3" > "$1"
  chmod +x "$1"
}

monitor_sandbox() { # sandbox with a monitor.sh copy whose jobs are all stubs
  sandbox
  cp "$MONITOR_SH" "$T/scripts/monitor.sh"
  printf '%s\n' 'ALERT_LOG="$HOME/monitor/alerts.log"' \
    'notify_alert() { echo "alert $2" >> "$CALLS"; }' > "$T/scripts/notify-lib.sh"
  job_stub "$T/claude-plugins-central/seed/marketplaces/pb-graphiti/scripts/backup.sh" graphiti-backup "$1"
  job_stub "$T/scripts/backup-offsite.sh" graphiti-offsite "$2"
  job_stub "$T/scripts/books-backup-status.sh" books-status 0
  job_stub "$T/scripts/books-offsite.sh" books-offsite 0
}

verdict() { # verdict <name> [failure reasons...] — no reasons = pass
  local name="$1"; shift
  if [ $# -eq 0 ]; then PASS=$((PASS+1)); echo "ok   - $name"; return; fi
  FAIL=$((FAIL+1)); echo "FAIL - $name (rc=$RC)"
  printf '       %s\n' "$@"
  sed 's/^/       | /' <<<"$OUT"
  sed 's/^/       calls: /' "$CALLS"
}

# ---------------------------------------------------------------------------
NAME="it keeps the graphiti config passphrase and dump pattern when no overrides are set"
sandbox
G="$T/backups/graphiti"; mkdir -p "$G"
printf 'RCLONE_REMOTE="b2:test/graphiti"\nOFFSITE_RETENTION=2\n' > "$T/.config/graphiti-offsite.env"
echo graphiti-secret > "$T/.config/graphiti-offsite-passphrase"
aged "$G/graphiti-2026-12-09.dump" '2 days ago' older
aged "$G/graphiti-2026-12-10.dump" '1 hour ago' newest
aged "$G/other.dump" '1 minute ago' not-graphiti
aged "$G/books-2026-12-11.tar.gz" '1 minute ago' not-graphiti
aged "$G/graphiti-2026-12-01.dump.enc" '5 days ago' stale-ciphertext
aged "$G/other.dump.enc" '5 days ago' not-ours
printf '%s\n' graphiti-2026-12-07.dump.enc graphiti-2026-12-08.dump.enc \
  graphiti-2026-12-09.dump.enc notes.txt > "$REMOTE_LS"
run backup-offsite.sh
why=()
[ "$RC" -eq 0 ] || why+=("expected rc 0")
EXPECTED="openssl enc -aes-256-cbc -pbkdf2 -salt -in $G/graphiti-2026-12-10.dump -out $G/graphiti-2026-12-10.dump.enc -pass file:$T/.config/graphiti-offsite-passphrase
rclone copy $G/graphiti-2026-12-10.dump.enc b2:test/graphiti/ --no-traverse
rclone lsf b2:test/graphiti/ --include *.dump.enc
rclone deletefile b2:test/graphiti/graphiti-2026-12-07.dump.enc
rclone deletefile b2:test/graphiti/graphiti-2026-12-08.dump.enc
rclone size b2:test/graphiti/ --json
rclone lsf b2:test/graphiti/ --include *.dump.enc"
[ "$(cat "$CALLS")" = "$EXPECTED" ] || why+=("call transcript differs from today's graphiti run" "expected:" "$EXPECTED")
[ -e "$G/graphiti-2026-12-01.dump.enc" ] && why+=("stale local graphiti .enc not pruned")
[ -e "$G/other.dump.enc" ] || why+=("pruned a local .enc outside graphiti-*.dump.enc")
grep -q 'offsite OK — remote holds 2 encrypted dump(s), 42 bytes total' <<<"$OUT" || why+=("summary line changed")
verdict "$NAME" "${why[@]}"

# ---------------------------------------------------------------------------
NAME="it encrypts the newest books bundle with the books passphrase"
books_sandbox
run books-offsite.sh
why=()
[ "$RC" -eq 0 ] || why+=("expected rc 0")
grep -c '^openssl ' "$CALLS" | grep -qx 1 || why+=("expected exactly one openssl call")
grep -qxF "openssl enc -aes-256-cbc -pbkdf2 -salt -in $BK/books-2026-12-10.tar.gz -out $BK/books-2026-12-10.tar.gz.enc -pass file:$T/.config/books-offsite-passphrase" "$CALLS" \
  || why+=("newest books bundle not encrypted with the books passphrase")
[ -s "$BK/books-2026-12-10.tar.gz.enc" ] || why+=("no local ciphertext next to the bundle")
verdict "$NAME" "${why[@]}"

# ---------------------------------------------------------------------------
NAME="it pushes the encrypted books bundle to the books remote"
books_sandbox
run books-offsite.sh
why=()
[ "$RC" -eq 0 ] || why+=("expected rc 0")
grep -qxF "rclone copy $BK/books-2026-12-10.tar.gz.enc b2:test/bigcapital/ --no-traverse" "$CALLS" \
  || why+=("encrypted bundle not copied to the books remote")
grep -q 'b2:test/graphiti' "$CALLS" && why+=("touched the graphiti remote")
grep -E '^rclone copy ' "$CALLS" | grep -qv '\.enc ' && why+=("pushed something that is not ciphertext")
verdict "$NAME" "${why[@]}"

# ---------------------------------------------------------------------------
NAME="it prunes the books remote to the retention count"
books_sandbox
printf '%s\n' books-2026-12-07.tar.gz.enc books-2026-12-08.tar.gz.enc \
  books-2026-12-09.tar.gz.enc README.txt > "$REMOTE_LS"
run books-offsite.sh
why=()
[ "$RC" -eq 0 ] || why+=("expected rc 0")
[ "$(grep '^rclone deletefile ' "$CALLS")" = "rclone deletefile b2:test/bigcapital/books-2026-12-07.tar.gz.enc
rclone deletefile b2:test/bigcapital/books-2026-12-08.tar.gz.enc" ] || why+=("expected only the 2 oldest books .enc deleted")
[ "$(LC_ALL=C sort "$REMOTE_LS")" = "README.txt
books-2026-12-09.tar.gz.enc
books-2026-12-10.tar.gz.enc" ] || why+=("remote should keep the newest 2 + unrelated files")
grep -q 'remote holds 2 encrypted' <<<"$OUT" || why+=("summary should count 2 books .enc")
verdict "$NAME" "${why[@]}"

# ---------------------------------------------------------------------------
NAME="it stays dormant when the books offsite config is missing"
books_sandbox
rm "$T/.config/books-offsite.env"
run books-offsite.sh
why=()
[ "$RC" -eq 0 ] || why+=("dormant must exit 0 so the dispatcher does not alert")
[ -s "$CALLS" ] && why+=("must not encrypt or push anything (graphiti config must not be used)")
grep -q "offsite dormant: no $T/.config/books-offsite.env" <<<"$OUT" || why+=("should say which config is missing")
verdict "$NAME" "${why[@]}"

# ---------------------------------------------------------------------------
NAME="it prunes old local encrypted books bundles"
books_sandbox
aged "$BK/books-2026-12-01.tar.gz.enc" '5 days ago' stale-ciphertext
aged "$BK/notes.enc" '5 days ago' not-ours
run books-offsite.sh
why=()
[ "$RC" -eq 0 ] || why+=("expected rc 0")
[ -e "$BK/books-2026-12-01.tar.gz.enc" ] && why+=("stale local books .enc not pruned")
[ -e "$BK/notes.enc" ] || why+=("pruned a local .enc that is not a books bundle")
[ -e "$BK/books-2026-12-10.tar.gz.enc" ] || why+=("pruned tonight's ciphertext")
verdict "$NAME" "${why[@]}"

# ---------------------------------------------------------------------------
NAME="it runs the books jobs in all backup even when a graphiti job fails"
why=()
for failing in graphiti-backup graphiti-offsite; do
  if [ "$failing" = graphiti-backup ]; then monitor_sandbox 1 0; else monitor_sandbox 0 3; fi
  run monitor.sh all-backup
  ran=$(grep '^job ' "$CALLS" | tr '\n' ' ')
  case "$ran" in
    "job graphiti-backup "*) ;;
    *) why+=("$failing fails: graphiti-backup must still run first (ran: $ran)") ;;
  esac
  for j in books-status books-offsite; do
    grep -qx "job $j" "$CALLS" || why+=("$failing fails: $j skipped (ran: $ran)")
    [ -f "$T/monitor/heartbeats/$j" ] || why+=("$failing fails: no $j heartbeat")
  done
  grep -qx "alert monitor: $failing failed (rc=$([ "$failing" = graphiti-backup ] && echo 1 || echo 3))" "$CALLS" \
    || why+=("$failing fails: its alert no longer fires")
done
verdict "$NAME" "${why[@]}"

# ---------------------------------------------------------------------------
NAME="it keeps books status dormant until enabled, then runs the check in billing-fpm"
sandbox
printf '#!/bin/bash\necho "docker $*" >> "$CALLS"\nexit 1\n' > "$T/bin/docker"; chmod +x "$T/bin/docker"
why=()
run books-backup-status.sh
[ "$RC" -eq 0 ] || why+=("disabled: must exit 0 so the dispatcher does not alert")
[ -s "$CALLS" ] && why+=("disabled: must not call docker")
grep -q "books-status dormant: no $T/.config/books-status.enabled" <<<"$OUT" || why+=("disabled: should name the enable flag")
touch "$T/.config/books-status.enabled"
run books-backup-status.sh
[ "$(cat "$CALLS")" = "docker exec -w /var/www/html billing-fpm php bin/books-backup-status.php" ] \
  || why+=("enabled: expected the status command in billing-fpm")
[ "$RC" -eq 1 ] || why+=("enabled: must pass the check's exit code through so the dispatcher alerts")
verdict "$NAME" "${why[@]}"

# ---------------------------------------------------------------------------
echo "pass=$PASS fail=$FAIL"
[ "$FAIL" -eq 0 ]
