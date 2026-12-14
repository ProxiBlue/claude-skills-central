#!/usr/bin/env python3
"""Off-box copy + restore test of the Craft Ready (pdf2vec) production database backups.

Host cron, daily. The droplet makes the backups itself (PdfToVec scripts/backup_db.py, run by
the pdf2vec-backup-daily/-weekly timers: SQLite online backup, integrity-checked, gzipped,
mode 600) into /var/backups/pdftovec/{daily,weekly}. This job:

1. Pulls both folders to DEST (default /home/large/backups/pdftovec-prod: the WD 4 TB disk,
   not the OS disk) with rsync over SSH. The source is an ~/.ssh/config alias
   (default `pdftovec-backup:`) whose key the droplet only accepts as
   `command="/usr/bin/rrsync -ro /var/backups/pdftovec"`: read-only, that one folder, no shell.
   The droplet holds no credentials for this machine.
2. Keeps its own longer history (KEEP_DAILY 30, KEEP_WEEKLY 26) whatever the droplet prunes.
3. Checks the newest copies are fresh (daily < 36 h, weekly < 8.5 days, by their UTC stamp).
4. Restore test on the newest daily: gunzip into a private temp dir, open it, PRAGMA
   integrity_check, row count per table. Compared with the last good test: a table that
   vanished, or one that had 20+ rows and lost more than half, fails the test.

Exit 1 on any problem, so cron-guard.sh alerts (desktop + email + alerts.log).
Log: one JSON line per run in ~/monitor/pdftovec-backup-pull.jsonl.

    PDFTOVEC_BACKUP_SOURCE=/some/dir/ pdftovec-backup-pull.py   # tests: a local folder as source
"""
import gzip
import json
import os
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import time
from datetime import UTC, datetime
from pathlib import Path

SOURCE = os.environ.get("PDFTOVEC_BACKUP_SOURCE", "pdftovec-backup:")
DEST = Path(os.environ.get("PDFTOVEC_BACKUP_DEST", "/home/large/backups/pdftovec-prod"))
LOG = Path(os.environ.get("PDFTOVEC_BACKUP_LOG", os.path.expanduser("~/monitor/pdftovec-backup-pull.jsonl")))
KEEP = {"daily": int(os.environ.get("KEEP_DAILY", "30")), "weekly": int(os.environ.get("KEEP_WEEKLY", "26"))}
MAX_AGE_H = {"daily": 36, "weekly": 8.5 * 24}
PREFIX, SUFFIX = "pdftovec-", ".sqlite.gz"
SHRINK_MIN_ROWS, SHRINK_MAX_LOSS = 20, 0.5
NOW = float(os.environ.get("PDFTOVEC_BACKUP_NOW", "0")) or time.time()  # tests only


def copies(folder: Path) -> list[Path]:
    return sorted(folder.glob(f"{PREFIX}*{SUFFIX}"))  # UTC stamps sort by age


def stamp_age_h(path: Path) -> float:
    stamp = path.name[len(PREFIX):-len(SUFFIX)]
    made = datetime.strptime(stamp, "%Y%m%d-%H%M").replace(tzinfo=UTC).timestamp()
    return (NOW - made) / 3600


def pull(tier: str) -> str:
    target = DEST / tier
    target.mkdir(parents=True, exist_ok=True)
    os.chmod(target, 0o700)
    cmd = ["rsync", "-a", "--chmod=D700,F600", "--include", f"{PREFIX}*{SUFFIX}", "--exclude", "*",
           "-e", "ssh -o BatchMode=yes -o ConnectTimeout=20", f"{SOURCE}{tier}/", f"{target}/"]
    r = subprocess.run(cmd, capture_output=True, text=True, timeout=1800)
    if r.returncode != 0:
        raise RuntimeError(f"rsync {tier} rc={r.returncode}: {(r.stderr or r.stdout).strip()[:300]}")
    return f"{tier}: {len(copies(target))} copies"


def prune(tier: str) -> int:
    old = copies(DEST / tier)[:-KEEP[tier]]
    for path in old:
        path.unlink()
    return len(old)


def restore_test(copy: Path) -> dict:
    with tempfile.TemporaryDirectory(dir=DEST, prefix=".restore-test-") as tmp:
        os.chmod(tmp, 0o700)
        db = Path(tmp) / "restored.sqlite"
        with gzip.open(copy, "rb") as packed, db.open("wb") as raw:
            shutil.copyfileobj(packed, raw)
        con = sqlite3.connect(f"file:{db}?mode=ro", uri=True)
        try:
            check = con.execute("PRAGMA integrity_check").fetchone()[0]
            if check != "ok":
                raise RuntimeError(f"integrity_check: {check}")
            tables = [row[0] for row in con.execute(
                "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' ORDER BY name")]
            if not tables:
                raise RuntimeError("restored database has no tables")
            return {name: con.execute(f'SELECT COUNT(*) FROM "{name}"').fetchone()[0] for name in tables}
        finally:
            con.close()


def compare(previous: dict, now: dict) -> list[str]:
    problems = [f"table {name} is gone" for name in previous if name not in now]
    for name, before in previous.items():
        after = now.get(name)
        if after is not None and before >= SHRINK_MIN_ROWS and after < before * (1 - SHRINK_MAX_LOSS):
            problems.append(f"table {name} shrank {before} -> {after}")
    return problems


def main() -> int:
    record = {"ts": datetime.fromtimestamp(NOW, UTC).isoformat(timespec="seconds"), "ok": False}
    problems = []
    try:
        record["pulled"] = [pull(tier) for tier in ("daily", "weekly")]
        record["pruned"] = {tier: prune(tier) for tier in KEEP}
        for tier in KEEP:
            found = copies(DEST / tier)
            if not found:
                problems.append(f"no {tier} copies")
            elif (age := stamp_age_h(found[-1])) > MAX_AGE_H[tier]:
                problems.append(f"newest {tier} copy {found[-1].name} is {age:.0f} h old")
        daily = copies(DEST / "daily")
        if daily:
            state_file = DEST / ".restore-test.json"
            try:
                previous = json.loads(state_file.read_text()).get("tables", {})
            except (OSError, ValueError):
                previous = {}
            counts = restore_test(daily[-1])
            record["tested"] = daily[-1].name
            record["tables"] = len(counts)
            shrink = compare(previous, counts)
            problems += shrink
            if not shrink:  # remember only a good result as the next baseline
                state_file.write_text(json.dumps({"copy": daily[-1].name, "tables": counts}))
                os.chmod(state_file, 0o600)
    except Exception as exc:  # report, then fail the job so cron-guard alerts
        problems.append(f"{type(exc).__name__}: {exc}")
    record["ok"] = not problems
    if problems:
        record["problems"] = problems
    LOG.parent.mkdir(parents=True, exist_ok=True)
    with LOG.open("a") as handle:
        handle.write(json.dumps(record) + "\n")
    print(json.dumps(record))
    return 0 if record["ok"] else 1


if __name__ == "__main__":
    sys.exit(main())
