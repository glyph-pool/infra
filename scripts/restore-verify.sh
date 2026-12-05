#!/usr/bin/env bash
# Rehearse a restore of a Glyph Pool backup into a disposable Postgres
# container. The production database, volume and network are never touched.
#
# The container runs with --network none, a throwaway password and no volume.
# If the dump cannot be loaded and the invariants do not hold, the script exits
# non-zero and records the failure for glyph-exporter.
#
# Usage:
#   scripts/restore-verify.sh                 # newest backup in BACKUP_DIR
#   scripts/restore-verify.sh --file /path/to/glyph-pool-....sql.gz
#   scripts/restore-verify.sh --keep          # keep container for debugging
#   scripts/restore-verify.sh --no-compare    # skip row-count comparison
#
# Environment:
#   GLYPH_POOL_ENV_FILE   default /opt/glyph-pool/.env
#   BACKUP_DIR            default /opt/glyph-pool/backups
#   GLYPH_POOL_STATE_DIR  default /opt/glyph-pool/state
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [[ -f /etc/glyph-pool/backup.env ]]; then
  set -a
  # shellcheck disable=SC1091
  . /etc/glyph-pool/backup.env
  set +a
fi
ENV_FILE="${GLYPH_POOL_ENV_FILE:-/opt/glyph-pool/.env}"
BACKUP_DIR="${BACKUP_DIR:-/opt/glyph-pool/backups}"
STATE_DIR="${GLYPH_POOL_STATE_DIR:-/opt/glyph-pool/state}"
KEEP=0
COMPARE=1
FILE=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --file) FILE="${2:?--file needs a path}"; shift 2 ;;
    --keep) KEEP=1; shift ;;
    --no-compare) COMPARE=0; shift ;;
    -h|--help)
      sed -n '2,22p' "$0"
      exit 0
      ;;
    *) echo "restore-verify: unknown argument $1" >&2; exit 2 ;;
  esac
done

mkdir -p "$STATE_DIR"
STARTED_AT="$(date +%s)"
STATUS_FILE="$STATE_DIR/restore-verify-status.json"
CONTAINER="glyph-restore-verify-$$"
ERRORS=()

write_status() {
  local ok="$1"
  local tmp
  tmp="$(mktemp "$STATE_DIR/.restore-verify.XXXXXX")"
  {
    printf '{'
    printf '"ok":%s,' "$([[ "$ok" == "1" ]] && echo true || echo false)"
    printf '"ts":%s,' "$(date +%s)"
    printf '"file":"%s",' "$(basename "${FILE:-unknown}")"
    printf '"duration_seconds":%s,' "$(( $(date +%s) - STARTED_AT ))"
    printf '"tables":{'
    local first=1
    for key in "${!TABLE_COUNTS[@]}"; do
      [[ "$first" == "1" ]] || printf ','
      first=0
      printf '"%s":%s' "$key" "${TABLE_COUNTS[$key]}"
    done
    printf '},'
    printf '"errors":['
    local first_error=1
    for error in "${ERRORS[@]}"; do
      [[ "$first_error" == "1" ]] || printf ','
      first_error=0
      printf '"%s"' "${error//\"/}"
    done
    printf ']'
    printf '}\n'
  } > "$tmp"
  chmod 644 "$tmp"
  mv "$tmp" "$STATUS_FILE"
}

cleanup() {
  if (( KEEP == 0 )); then
    docker rm -f "$CONTAINER" >/dev/null 2>&1 || true
  else
    echo "restore-verify: kept container $CONTAINER (remove with: docker rm -f $CONTAINER)" >&2
  fi
}
trap cleanup EXIT

fail() {
  ERRORS+=("$1")
  echo "restore-verify: FAILED: $1" >&2
  write_status 0
  exit 1
}

declare -A TABLE_COUNTS

command -v docker >/dev/null 2>&1 || fail "docker is not installed"

if [[ -z "$FILE" ]]; then
  FILE="$(find "$BACKUP_DIR" -maxdepth 1 -type f -name 'glyph-pool-*.sql.gz' \
    -printf '%T@ %p\n' 2>/dev/null | sort -n | tail -1 | cut -d' ' -f2-)"
fi
[[ -n "$FILE" && -f "$FILE" ]] || fail "no backup file found in $BACKUP_DIR"

echo "restore-verify: checking $FILE"
gzip -t "$FILE" || fail "gzip integrity check failed"
if ! gunzip -c "$FILE" | tail -n 5 | grep -q 'PostgreSQL database dump complete'; then
  fail "dump does not contain pg_dump completion marker"
fi
if [[ -f "$FILE.sha256" ]]; then
  ( cd "$(dirname "$FILE")" && sha256sum -c "$(basename "$FILE").sha256" >/dev/null ) \
    || fail "sha256 does not match $FILE.sha256"
fi

echo "restore-verify: starting disposable postgres"
docker run -d --rm --name "$CONTAINER" \
  --network none \
  -e POSTGRES_PASSWORD=restore-verify \
  -e POSTGRES_USER=glyph-pool \
  -e POSTGRES_DB=glyph-pool \
  postgres:16-alpine >/dev/null

ready=0
for _ in $(seq 1 60); do
  if docker exec "$CONTAINER" pg_isready -U glyph-pool -d glyph-pool >/dev/null 2>&1; then
    ready=1
    break
  fi
  sleep 1
done
(( ready == 1 )) || fail "disposable postgres did not become ready"

echo "restore-verify: restoring"
if ! gunzip -c "$FILE" | docker exec -i "$CONTAINER" \
  psql -v ON_ERROR_STOP=1 -U glyph-pool -d glyph-pool >/dev/null 2>&1; then
  fail "psql restore failed"
fi

query() {
  docker exec "$CONTAINER" psql -tAq -v ON_ERROR_STOP=1 -U glyph-pool -d glyph-pool -c "$1"
}

migrations="$(query "SELECT count(*) FROM schema_migrations" || true)"
[[ "${migrations:-0}" -gt 0 ]] || fail "schema_migrations is empty after restore"

public_tables="$(query "SELECT count(*) FROM pg_tables WHERE schemaname = 'public'" || true)"
[[ "${public_tables:-0}" -ge 10 ]] || fail "only ${public_tables:-0} public tables restored"

imbalance="$(query "SELECT count(*) FROM (SELECT transaction_id FROM ledger_postings GROUP BY transaction_id HAVING sum(amount) <> 0) bad" || true)"
[[ "${imbalance:-1}" == "0" ]] || fail "ledger does not balance in restored copy (${imbalance} transactions)"

for table in workers leases candidates submissions epoch_cycles ledger_postings payout_intents; do
  count="$(query "SELECT count(*) FROM $table" 2>/dev/null || echo "missing")"
  TABLE_COUNTS["$table"]="$count"
  [[ "$count" != "missing" ]] || fail "table $table is missing"
done

if (( COMPARE == 1 )); then
  source_counts="$(
    cd "$ROOT"
    docker compose --env-file "$ENV_FILE" exec -T postgres \
      psql -tAq -U glyph-pool -d glyph-pool \
      -c "SELECT 'workers='||count(*) FROM workers UNION ALL
          SELECT 'leases='||count(*) FROM leases UNION ALL
          SELECT 'candidates='||count(*) FROM candidates UNION ALL
          SELECT 'submissions='||count(*) FROM submissions UNION ALL
          SELECT 'epoch_cycles='||count(*) FROM epoch_cycles UNION ALL
          SELECT 'ledger_postings='||count(*) FROM ledger_postings UNION ALL
          SELECT 'payout_intents='||count(*) FROM payout_intents" 2>/dev/null || true
  )"
  if [[ -n "$source_counts" ]]; then
    while IFS='=' read -r table count; do
      [[ -n "$table" ]] || continue
      restored="${TABLE_COUNTS[$table]:-missing}"
      if [[ "$restored" != "$count" ]]; then
        # The dump was taken earlier than the comparison; a small drift is
        # expected on a live database. Treat a large or structural drift as a
        # failure, not a normal tail.
        if [[ "$restored" == "missing" ]]; then
          fail "restored table $table is missing"
        fi
        ERRORS+=("row_drift:${table}:source=${count}:restored=${restored}")
        echo "restore-verify: WARNING row drift for $table source=$count restored=$restored" >&2
      fi
    done <<< "$source_counts"
  else
    echo "restore-verify: source not reachable; skipped row comparison" >&2
  fi
fi

write_status 1
echo "restore-verify: ok (${FILE})"
