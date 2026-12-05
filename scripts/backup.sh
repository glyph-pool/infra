#!/usr/bin/env bash
# Consistent logical backup of the Glyph Pool Postgres database.
#
# Guarantees:
#   * one backup at a time (flock);
#   * the dump is gzip-integrity-checked and ends with pg_dump's completion
#     marker before it is reported as successful;
#   * a SHA-256 sidecar is written next to the dump;
#   * retention keeps both an age window and a minimum number of files;
#   * an optional off-host hook is executed and its failure fails the run;
#   * /opt/glyph-pool/state/backup-status.json is written atomically for
#     glyph-exporter (metrics are optional; the file is always written).
#
# Environment:
#   GLYPH_POOL_ENV_FILE   default /opt/glyph-pool/.env
#   BACKUP_DIR            default /opt/glyph-pool/backups
#   GLYPH_POOL_STATE_DIR  default /opt/glyph-pool/state
#   BACKUP_KEEP_DAYS      default 14
#   BACKUP_KEEP_MIN       default 7
#   BACKUP_OFFSITE_HOOK   optional executable called as: hook <dump> <sha256>
#   BACKUP_OFFSITE_REQUIRED default 1 (set 0 to warn instead of failing)
#   BACKUP_MIN_FREE_MB    default 512
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# Optional host-level settings (off-host hook, retention). systemd passes this
# via EnvironmentFile; source it for manual runs too.
if [[ -f /etc/glyph-pool/backup.env ]]; then
  set -a
  # shellcheck disable=SC1091
  . /etc/glyph-pool/backup.env
  set +a
fi
ENV_FILE="${GLYPH_POOL_ENV_FILE:-/opt/glyph-pool/.env}"
DEST="${BACKUP_DIR:-/opt/glyph-pool/backups}"
STATE_DIR="${GLYPH_POOL_STATE_DIR:-/opt/glyph-pool/state}"
KEEP_DAYS="${BACKUP_KEEP_DAYS:-14}"
KEEP_MIN="${BACKUP_KEEP_MIN:-7}"
OFFSITE_HOOK="${BACKUP_OFFSITE_HOOK:-}"
OFFSITE_REQUIRED="${BACKUP_OFFSITE_REQUIRED:-1}"
MIN_FREE_MB="${BACKUP_MIN_FREE_MB:-512}"

mkdir -p "$DEST" "$STATE_DIR"
chmod 755 "$STATE_DIR"
umask 077
cd "$ROOT"

STATUS_FILE="$STATE_DIR/backup-status.json"
LAST_SUCCESS_FILE="$DEST/.last-success"
STARTED_AT="$(date +%s)"

write_status() {
  local ok="$1" ts="$2" bytes="$3" sha="$4" error="${5:-}" offsite="${6:-false}"
  local tmp
  tmp="$(mktemp "$STATE_DIR/.backup-status.XXXXXX")"
  {
    printf '{'
    printf '"ok":%s,' "$([[ "$ok" == "1" ]] && echo true || echo false)"
    printf '"ts":%s,' "${ts:-0}"
    printf '"attempt_ts":%s,' "$(date +%s)"
    printf '"bytes":%s,' "${bytes:-0}"
    printf '"sha256":"%s",' "${sha:-}"
    printf '"duration_seconds":%s,' "$(( $(date +%s) - STARTED_AT ))"
    printf '"offsite_configured":%s,' "$([[ -n "$OFFSITE_HOOK" ]] && echo true || echo false)"
    printf '"offsite":%s,' "$offsite"
    if [[ -n "$OFFSITE_HOOK" && "$offsite" == "true" ]]; then
      printf '"offsite_ts":%s,' "$(date +%s)"
    else
      printf '"offsite_ts":0,'
    fi
    printf '"error":"%s"' "${error//\"/}"
    printf '}\n'
  } > "$tmp"
  chmod 644 "$tmp"
  mv "$tmp" "$STATUS_FILE"
}

previous_success() {
  if [[ -f "$LAST_SUCCESS_FILE" ]]; then
    tr -dc '0-9' < "$LAST_SUCCESS_FILE" || true
  fi
}

fail() {
  local message="$1"
  echo "backup: FAILED: $message" >&2
  write_status 0 "$(previous_success)" 0 "" "$message" false
  exit 1
}

if [[ -e .env && ! -L .env ]]; then
  fail ".env exists and is not a symlink; refusing to replace it"
fi
ln -sfn "$ENV_FILE" .env

# One run at a time. A second timer invocation exits successfully without
# touching the current dump.
exec 9>"$DEST/.backup.lock"
if ! flock -n 9; then
  echo "backup: another run holds $DEST/.backup.lock; skipping" >&2
  exit 0
fi

[[ -f "$ENV_FILE" ]] || fail "missing $ENV_FILE"
command -v docker >/dev/null 2>&1 || fail "docker is not installed"

available_mb="$(df -Pm "$DEST" | awk 'NR==2 {print $4}')"
if [[ -n "$available_mb" ]] && (( available_mb < MIN_FREE_MB )); then
  fail "only ${available_mb} MiB free in $DEST (min ${MIN_FREE_MB} MiB)"
fi

TS="$(date -u +%Y%m%dT%H%M%SZ)"
FILE="$DEST/glyph-pool-$TS.sql.gz"
SHA_FILE="$FILE.sha256"
TMP_FILE="$FILE.partial"
trap 'rm -f "$TMP_FILE"' EXIT

echo "backup: dumping glyph-pool to $FILE"
if ! docker compose --env-file "$ENV_FILE" exec -T postgres \
  pg_dump -U glyph-pool -d glyph-pool \
  --clean --if-exists --no-owner --no-privileges \
  | gzip -9 > "$TMP_FILE"; then
  fail "pg_dump/gzip failed"
fi

[[ -s "$TMP_FILE" ]] || fail "dump is empty"
gzip -t "$TMP_FILE" || fail "gzip integrity check failed"
if ! gunzip -c "$TMP_FILE" | tail -n 5 | grep -q 'PostgreSQL database dump complete'; then
  fail "dump does not contain pg_dump completion marker"
fi

mv "$TMP_FILE" "$FILE"
SHA="$(sha256sum "$FILE" | awk '{print $1}')"
printf '%s  %s\n' "$SHA" "$(basename "$FILE")" > "$SHA_FILE"
SIZE="$(stat -c %s "$FILE")"
printf '%s' "$(date +%s)" > "$LAST_SUCCESS_FILE"

OFFSITE="false"
if [[ -n "$OFFSITE_HOOK" ]]; then
  [[ -x "$OFFSITE_HOOK" ]] || fail "BACKUP_OFFSITE_HOOK is not executable: $OFFSITE_HOOK"
  echo "backup: running off-host hook $OFFSITE_HOOK"
  if "$OFFSITE_HOOK" "$FILE" "$SHA_FILE"; then
    OFFSITE="true"
  elif [[ "$OFFSITE_REQUIRED" == "1" ]]; then
    # Keep the local success timestamp; only the off-host copy failed.
    write_status 0 "$(date +%s)" "$SIZE" "$SHA" "off-host hook failed" false
    echo "backup: FAILED: off-host hook failed (BACKUP_OFFSITE_REQUIRED=1)" >&2
    exit 1
  else
    echo "backup: WARNING off-host hook failed (allowed by BACKUP_OFFSITE_REQUIRED=0)" >&2
  fi
fi

# Retention: delete dumps older than KEEP_DAYS, but always retain KEEP_MIN.
mapfile -t OLD < <(
  find "$DEST" -maxdepth 1 -type f -name 'glyph-pool-*.sql.gz' -mtime "+$KEEP_DAYS" \
    -printf '%T@ %p\n' | sort -n | cut -d' ' -f2-
)
COUNT="$(find "$DEST" -maxdepth 1 -type f -name 'glyph-pool-*.sql.gz' | wc -l)"
for old in "${OLD[@]}"; do
  [[ -n "$old" ]] || continue
  if (( COUNT > KEEP_MIN )); then
    rm -f "$old" "$old.sha256"
    COUNT=$((COUNT - 1))
  fi
done

write_status 1 "$(date +%s)" "$SIZE" "$SHA" "" "$OFFSITE"
echo "$FILE"
echo "backup: ok sha256=$SHA bytes=$SIZE offsite=$OFFSITE"
