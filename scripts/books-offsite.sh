#!/bin/bash
# Off-site copy of the nightly books bundle (Bigcapital stack, billing task 034).
# Same encrypt-then-push as Graphiti — backup-offsite.sh, NOT a fork — pointed
# at the books config, passphrase and bundle directory.
#
# DORMANT until configured. Needs ~/.config/books-offsite.env:
#   RCLONE_REMOTE="b2:dev-env/bigcapital"
#   OFFSITE_RETENTION=30
# CRITICAL for restore: ~/.config/books-offsite-passphrase (separate from the
# Graphiti one) MUST also be stored in the password manager.

export OFFSITE_CFG="$HOME/.config/books-offsite.env"
export OFFSITE_PASSPHRASE_FILE="$HOME/.config/books-offsite-passphrase"
export BACKUP_DIR="$HOME/workspace/proxiblue/billing/storage/books-backups"
export DUMP_GLOB='books-*.tar.gz'
export ENC_GLOB='books-*.tar.gz.enc'
exec "$(dirname "${BASH_SOURCE[0]}")/backup-offsite.sh"
