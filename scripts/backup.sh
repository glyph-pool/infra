#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENV_FILE="${GLYPH_POOL_ENV_FILE:-/opt/glyph-pool/.env}"
DEST="${BACKUP_DIR:-/opt/glyph-pool/backups}"
KEEP_DAYS="${BACKUP_KEEP_DAYS:-14}"
mkdir -p "$DEST"
umask 077
cd "$ROOT"
ln -sfn "$ENV_FILE" .env
TS="$(date -u +%Y%m%dT%H%M%SZ)"
FILE="$DEST/glyph-pool-$TS.sql.gz"
docker compose --env-file "$ENV_FILE" exec -T postgres pg_dump -U glyph-pool -d glyph-pool | gzip -9 > "$FILE"
test -s "$FILE"
find "$DEST" -type f -name 'glyph-pool-*.sql.gz' -mtime "+$KEEP_DAYS" -delete
echo "$FILE"
