#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENV_FILE="${GLYPH_POOL_ENV_FILE:-/opt/glyph-pool/.env}"
cd "$ROOT"
ln -sfn "$ENV_FILE" .env
compose=(docker compose --env-file "$ENV_FILE")
"${compose[@]}" ps
"${compose[@]}" exec -T caddy wget -qO- http://127.0.0.1:8080/health
printf '\n'
"${compose[@]}" exec -T caddy wget -qO- http://127.0.0.1:8080/api/v1/pool/summary
printf '\n'
