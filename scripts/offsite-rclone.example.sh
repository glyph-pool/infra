#!/usr/bin/env bash
# Example off-host backup hook for backup.sh.
#
# Install rclone and configure a remote (outside this repository, mode 0600):
#   sudo apt-get install -y rclone
#   rclone config          # create a remote named e.g. "glyph-backups"
#   sudo install -m 0755 scripts/offsite-rclone.example.sh /opt/glyph-pool/hooks/offsite-rclone.sh
#   echo 'BACKUP_OFFSITE_HOOK=/opt/glyph-pool/hooks/offsite-rclone.sh' | \
#     sudo tee -a /etc/glyph-pool/backup.env
#   echo 'BACKUP_RCLONE_REMOTE=glyph-backups:glyph-pool' | \
#     sudo tee -a /etc/glyph-pool/backup.env
#
# backup.sh calls: <hook> <dump-file> <sha256-file>
# The hook must exit non-zero if the copy or verification fails.
set -euo pipefail

FILE="${1:?usage: offsite-rclone.sh <dump> <sha256-file>}"
SHA_FILE="${2:?usage: offsite-rclone.sh <dump> <sha256-file>}"
REMOTE="${BACKUP_RCLONE_REMOTE:?BACKUP_RCLONE_REMOTE is required (e.g. glyph-backups:glyph-pool)}"

BASE="$(basename "$FILE")"
DEST="$REMOTE/$(date -u +%Y/%m)"

command -v rclone >/dev/null 2>&1 || { echo "rclone is not installed" >&2; exit 1; }

rclone copyto "$FILE" "$DEST/$BASE"
rclone copyto "$SHA_FILE" "$DEST/$BASE.sha256"

# Verify hashes rather than trusting the upload exit status.
rclone check "$(dirname "$FILE")" "$DEST" \
  --include "$BASE" --one-way

echo "offsite: uploaded $DEST/$BASE"
