#!/bin/bash
# books-status — the billing app's books backup + restore-drill check
# (bin/books-backup-status.php, billing task 023), run inside billing-fpm.
# Non-zero when the nightly bundle is stale/missing or the restore drill failed,
# so the monitor dispatcher alerts.
#
# DORMANT until enabled: the restore drill fails on empty tables, so enable it
# only AFTER the Xero import is applied (cutover runbook step):
#   touch ~/.config/books-status.enabled

set -u
FLAG="$HOME/.config/books-status.enabled"

log() { printf '[%s] %s\n' "$(date '+%F %T')" "$*"; }

[ -f "$FLAG" ] || { log "books-status dormant: no $FLAG (enable after the books import)"; exit 0; }
exec docker exec -w /var/www/html billing-fpm php bin/books-backup-status.php
