#!/usr/bin/env bash
set -euo pipefail

TARGET="${1:-all}"
TAG="${2:-latest}"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENV_FILE="${GLYPH_POOL_ENV_FILE:-/opt/glyph-pool/.env}"
PLATFORM_SERVICES=(gateway scheduler verifier indexer submitter accounting payout governance auth)

if [[ ! "$TAG" =~ ^[A-Za-z0-9._-]+$ ]]; then
  echo "invalid tag" >&2
  exit 2
fi
if [[ ! -f "$ENV_FILE" ]]; then
  echo "missing $ENV_FILE" >&2
  exit 2
fi
cd "$ROOT"
ln -sfn "$ENV_FILE" .env

compose=(docker compose --env-file "$ENV_FILE")

set_env() {
  local key="$1" value="$2" tmp
  tmp="$(mktemp)"
  sed "s|^${key}=.*|${key}=${value}|" "$ENV_FILE" > "$tmp"
  chmod 600 "$tmp"
  mv "$tmp" "$ENV_FILE"
}

CHECK_API=1
case "$TARGET" in
  web) CHECK_API=0 ;; 
esac
case "$TARGET" in
  platform)
    set_env PLATFORM_TAG "$TAG"
    "${compose[@]}" up -d postgres redis
    "${compose[@]}" pull "${PLATFORM_SERVICES[@]}"
    "${compose[@]}" run --rm migrate
    "${compose[@]}" up -d --no-deps --force-recreate "${PLATFORM_SERVICES[@]}"
    ;;
  web)
    set_env WEB_TAG "$TAG"
    "${compose[@]}" pull web
    "${compose[@]}" up -d --no-deps --force-recreate web
    "${compose[@]}" up -d --no-deps --force-recreate caddy cloudflared
    ;;
  all)
    set_env PLATFORM_TAG "$TAG"
    "${compose[@]}" pull
    "${compose[@]}" run --rm migrate
    "${compose[@]}" up -d --remove-orphans
    ;;
  *)
    echo "usage: $0 <platform|web|all> <tag>" >&2
    exit 2
    ;;
esac

"${compose[@]}" ps
if ! "${compose[@]}" ps --services --filter status=running | grep -qx caddy; then
  echo "health: edge not running yet; skipped"
  exit 0
fi
for _ in $(seq 1 30); do
  if "${compose[@]}" exec -T caddy wget -qO- http://127.0.0.1:8080/health | grep -q ok; then
    if [[ "$CHECK_API" == "0" ]] || "${compose[@]}" exec -T caddy wget -qO- http://127.0.0.1:8080/api/v1/pool/summary | grep -q '"mode"'; then
      echo "health: ok"
      exit 0
    fi
  fi
  sleep 2
done
echo "health: failed" >&2
"${compose[@]}" ps >&2
exit 1
