#!/usr/bin/env bash
# Close one accounting epoch, then run payout reconciliation, through the
# internal Compose network. Writes /opt/glyph-pool/state/accounting-close.json
# for glyph-exporter so the alert rules can see close mismatches.
#
# Usage:
#   scripts/epoch-close.sh                 # current indexer epoch, real close
#   scripts/epoch-close.sh --epoch 242
#   scripts/epoch-close.sh --dry-run       # dry-run close only
#
# Requires ACCOUNTING_TOKEN and PAYOUT_TOKEN in /opt/glyph-pool/.env. The
# helper uses a pinned curl image on the Compose network because Caddy is the
# only component with an internal HTTP client and it cannot report bodies on
# error. The image is pulled once; it handles no secrets on disk.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENV_FILE="${GLYPH_POOL_ENV_FILE:-/opt/glyph-pool/.env}"
STATE_DIR="${GLYPH_POOL_STATE_DIR:-/opt/glyph-pool/state}"
CURL_IMAGE="${CURL_IMAGE:-curlimages/curl:8.10.1}"
EPOCH=""
DRY_RUN=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --epoch) EPOCH="${2:?--epoch needs a value}"; shift 2 ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help) sed -n '2,14p' "$0"; exit 0 ;;
    *) echo "epoch-close: unknown argument $1" >&2; exit 2 ;;
  esac
done

mkdir -p "$STATE_DIR"
STARTED_AT="$(date +%s)"
STATUS_FILE="$STATE_DIR/accounting-close.json"

[[ -f "$ENV_FILE" ]] || { echo "epoch-close: missing $ENV_FILE" >&2; exit 1; }
command -v docker >/dev/null 2>&1 || { echo "epoch-close: docker is not installed" >&2; exit 1; }
command -v jq >/dev/null 2>&1 || { echo "epoch-close: jq is not installed" >&2; exit 1; }
cd "$ROOT"
set -a
# shellcheck disable=SC1090
. "$ENV_FILE"
set +a

[[ -n "${ACCOUNTING_TOKEN:-}" ]] || { echo "epoch-close: ACCOUNTING_TOKEN is empty" >&2; exit 1; }
[[ -n "${PAYOUT_TOKEN:-}" ]] || { echo "epoch-close: PAYOUT_TOKEN is empty" >&2; exit 1; }

CADDY_CONTAINER="$(docker compose --env-file "$ENV_FILE" ps -q caddy)"
[[ -n "$CADDY_CONTAINER" ]] || { echo "epoch-close: caddy is not running" >&2; exit 1; }
NETWORK="$(docker inspect -f '{{range $k,$v := .NetworkSettings.Networks}}{{$k}}{{"\n"}}{{end}}' "$CADDY_CONTAINER" | head -1)"
[[ -n "$NETWORK" ]] || { echo "epoch-close: cannot determine Compose network" >&2; exit 1; }

STATUS="error"
CLOSE_HTTP=0
RECONCILE_STATUS=""
VARIANCE="0"
SNAPSHOT=""
REPORT_SHA=""
ERROR=""

sanitize_error() {
  ERROR="${ERROR//$'\n'/ }"
  ERROR="${ERROR//$'\r'/ }"
  ERROR="${ERROR//\\/\\\\}"
  ERROR="${ERROR:0:400}"
}

write_status() {
  local tmp
  sanitize_error
  tmp="$(mktemp "$STATE_DIR/.accounting-close.XXXXXX")"
  {
    printf '{'
    printf '"ts":%s,' "$(date +%s)"
    printf '"attempt_ts":%s,' "$(date +%s)"
    printf '"epoch":%s,' "${EPOCH:-0}"
    printf '"status":"%s",' "$STATUS"
    printf '"dry_run":%s,' "$([[ "$DRY_RUN" == "1" ]] && echo true || echo false)"
    printf '"http_status":%s,' "${CLOSE_HTTP:-0}"
    printf '"snapshot_sha256":"%s",' "${SNAPSHOT//\"/}"
    printf '"reconcile_status":"%s",' "${RECONCILE_STATUS//\"/}"
    printf '"variance_qu":"%s",' "${VARIANCE//\"/}"
    printf '"report_sha256":"%s",' "${REPORT_SHA//\"/}"
    printf '"duration_seconds":%s,' "$(( $(date +%s) - STARTED_AT ))"
    printf '"error":"%s"' "${ERROR//\"/}"
    printf '}\n'
  } > "$tmp"
  chmod 644 "$tmp"
  mv "$tmp" "$STATUS_FILE"
}

# post <path> <token> <json> ; sets RESP_BODY and RESP_CODE
post() {
  local path="$1" token="$2" payload="$3" raw
  raw="$(
    docker run --rm --network "$NETWORK" \
      -e "TOKEN=$token" \
      "$CURL_IMAGE" \
      -sS --max-time 60 \
      -H "Authorization: Bearer $token" \
      -H "Content-Type: application/json" \
      -X POST --data "$payload" \
      -w '\n%{http_code}' \
      "http://$path"
  )" || return 1
  RESP_CODE="${raw##*$'\n'}"
  RESP_BODY="${raw%$'\n'*}"
}

get() {
  local path="$1"
  docker run --rm --network "$NETWORK" "$CURL_IMAGE" \
    -sS --max-time 30 "http://$path"
}

if [[ -z "$EPOCH" ]]; then
  EPOCH="$(get indexer:8080/v1/indexer/status | jq -r '.epoch // empty' 2>/dev/null || true)"
  [[ -n "$EPOCH" ]] || { ERROR="cannot read current epoch from indexer"; write_status; exit 1; }
fi
[[ "$EPOCH" =~ ^[1-9][0-9]*$ ]] || { ERROR="invalid epoch"; write_status; exit 1; }

if (( DRY_RUN == 1 )); then
  if post accounting:8080/v1/accounting/close "$ACCOUNTING_TOKEN" \
    "{\"epoch\":$EPOCH,\"dry_run\":true}"; then
    CLOSE_HTTP="$RESP_CODE"
    if [[ "$RESP_CODE" == "200" ]]; then
      STATUS="dry_run"
      SNAPSHOT="$(jq -r '.snapshot_sha256 // empty' <<< "$RESP_BODY" 2>/dev/null || true)"
      echo "$RESP_BODY"
    else
      ERROR="$RESP_BODY"
    fi
  else
    ERROR="curl failed"
  fi
  write_status
  [[ "$STATUS" == "dry_run" ]] || exit 1
  exit 0
fi

echo "epoch-close: closing epoch $EPOCH"
if post accounting:8080/v1/accounting/close "$ACCOUNTING_TOKEN" \
  "{\"epoch\":$EPOCH,\"dry_run\":false}"; then
  CLOSE_HTTP="$RESP_CODE"
  SNAPSHOT="$(jq -r '.snapshot_sha256 // empty' <<< "$RESP_BODY" 2>/dev/null || true)"
  case "$RESP_CODE" in
    200)
      STATUS="ok"
      ;;
    409)
      if grep -q 'epoch_closed_snapshot_mismatch' <<< "$RESP_BODY"; then
        STATUS="mismatch"
      else
        STATUS="error"
      fi
      ERROR="$RESP_BODY"
      ;;
    *)
      STATUS="error"
      ERROR="$RESP_BODY"
      ;;
  esac
else
  STATUS="error"
  ERROR="curl failed calling accounting close"
fi

if [[ "$STATUS" == "ok" ]]; then
  echo "epoch-close: reconciling payouts for epoch $EPOCH"
  if post payout:8080/v1/payout/reconcile "$PAYOUT_TOKEN" "{\"epoch\":$EPOCH}"; then
    RECONCILE_STATUS="$(jq -r '.status // "error"' <<< "$RESP_BODY" 2>/dev/null || echo error)"
    VARIANCE="$(jq -r '.totals.variance_qu // "0"' <<< "$RESP_BODY" 2>/dev/null || echo 0)"
    REPORT_SHA="$(jq -r '.report_sha256 // empty' <<< "$RESP_BODY" 2>/dev/null || true)"
    if [[ "$RECONCILE_STATUS" != "zero_variance" ]]; then
      ERROR="reconciliation status $RECONCILE_STATUS"
    fi
  else
    RECONCILE_STATUS="error"
    ERROR="curl failed calling payout reconcile"
  fi
fi

write_status
echo "close=$STATUS reconcile=${RECONCILE_STATUS:-skipped} variance=$VARIANCE"
if [[ "$STATUS" != "ok" ]]; then
  exit 1
fi
if [[ -n "$RECONCILE_STATUS" && "$RECONCILE_STATUS" != "zero_variance" ]]; then
  exit 1
fi
