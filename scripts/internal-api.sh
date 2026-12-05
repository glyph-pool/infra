#!/usr/bin/env bash
# Call an internal Glyph Pool endpoint through the Compose network with the
# correct bearer token, without publishing any service port.
#
# Usage:
#   scripts/internal-api.sh GET  /v1/submitter/status
#   scripts/internal-api.sh POST /v1/submitter/reset
#   scripts/internal-api.sh GET  /v1/scheduler/status
#   scripts/internal-api.sh POST /v1/payout/reconcile '{"epoch":242}'
#   scripts/internal-api.sh --service gateway GET /v1/pool/summary
#
# Tokens are read from /opt/glyph-pool/.env and passed to the curl container via
# its environment, never on the host command line. The pinned curl image is
# pulled once. Exit status is 0 for 2xx, non-zero otherwise; the body is always
# printed.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENV_FILE="${GLYPH_POOL_ENV_FILE:-/opt/glyph-pool/.env}"
CURL_IMAGE="${CURL_IMAGE:-curlimages/curl:8.10.1}"
SERVICE=""

if [[ "${1:-}" == "--service" ]]; then
  SERVICE="${2:?--service needs a value}"
  shift 2
fi
METHOD="${1:?usage: internal-api.sh [--service name] METHOD PATH [JSON]}"
PATH_ARG="${2:?usage: internal-api.sh [--service name] METHOD PATH [JSON]}"
PAYLOAD="${3:-}"

[[ -f "$ENV_FILE" ]] || { echo "internal-api: missing $ENV_FILE" >&2; exit 1; }
cd "$ROOT"
set -a
# shellcheck disable=SC1090
. "$ENV_FILE"
set +a

if [[ -z "$SERVICE" ]]; then
  case "$PATH_ARG" in
    /v1/accounting*) SERVICE=accounting; TOKEN="${ACCOUNTING_TOKEN:-}" ;;
    /v1/payout*) SERVICE=payout; TOKEN="${PAYOUT_TOKEN:-}" ;;
    /v1/governance*) SERVICE=governance; TOKEN="${GOVERNANCE_TOKEN:-}" ;;
    /v1/submitter*) SERVICE=submitter; TOKEN="${SUBMITTER_TOKEN:-}" ;;
    /v1/scheduler*) SERVICE=scheduler; TOKEN="${SCHEDULER_TOKEN:-}" ;;
    /v1/indexer*) SERVICE=indexer; TOKEN="" ;;
    /*) SERVICE=gateway; TOKEN="" ;;
    *) echo "internal-api: path must start with /" >&2; exit 2 ;;
  esac
else
  TOKEN=""
fi

CADDY_CONTAINER="$(docker compose --env-file "$ENV_FILE" ps -q caddy)"
[[ -n "$CADDY_CONTAINER" ]] || { echo "internal-api: caddy is not running" >&2; exit 1; }
NETWORK="$(docker inspect -f '{{range $k,$v := .NetworkSettings.Networks}}{{$k}}{{"\n"}}{{end}}' "$CADDY_CONTAINER" | head -1)"
[[ -n "$NETWORK" ]] || { echo "internal-api: cannot determine Compose network" >&2; exit 1; }

URL="http://${SERVICE}:8080${PATH_ARG}"
HEADERS=()
if [[ -n "${TOKEN:-}" ]]; then
  HEADERS+=(-H "Authorization: Bearer ${TOKEN}")
fi

cmd=(docker run --rm --network "$NETWORK" "$CURL_IMAGE" -sS --max-time 60
  -X "$METHOD" "${HEADERS[@]}" -w '\n%{http_code}')
if [[ -n "$PAYLOAD" ]]; then
  cmd+=(-H "Content-Type: application/json" --data "$PAYLOAD")
fi
cmd+=("$URL")

raw="$("${cmd[@]}")" || { echo "internal-api: curl failed" >&2; exit 1; }
code="${raw##*$'\n'}"
body="${raw%$'\n'*}"
printf '%s\n' "$body"
if ! [[ "$code" =~ ^[0-9]{3}$ ]]; then
  echo "internal-api: unparseable HTTP status" >&2
  exit 1
fi
if [[ "$code" -lt 200 || "$code" -ge 300 ]]; then
  echo "internal-api: HTTP $code" >&2
  exit 1
fi
