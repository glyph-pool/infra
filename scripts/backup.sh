#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENV_FILE="${ABYSSPOOL_ENV_FILE:-/opt/abysspool/.env}"
DEST="${BACKUP_DIR:-/opt/abysspool/backups}"
KEEP_DAYS="${BACKUP_KEEP_DAYS:-14}"
mkdir -p "$DEST"
umask 077
cd "$ROOT"
ln -sfn "$ENV_FILE" .env
TS="$(date -u +%Y%m%dT%H%M%SZ)"
FILE="$DEST/abysspool-$TS.sql.gz"
docker compose --env-file "$ENV_FILE" exec -T postgres pg_dump -U abysspool -d abysspool | gzip -9 > "$FILE"
test -s "$FILE"
find "$DEST" -type f -name 'abysspool-*.sql.gz' -mtime "+$KEEP_DAYS" -delete
echo "$FILE"
