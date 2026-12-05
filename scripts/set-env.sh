#!/usr/bin/env bash
# Atomically set or append KEY=VALUE in the deployment .env without losing its
# 0600 mode. Intended for runbooks; do not use it for secrets that need a
# different owner.
#
#   scripts/set-env.sh SCHEDULER_DRAIN true
#   scripts/set-env.sh SUBMITTER_MODE canary
#
# Environment: GLYPH_POOL_ENV_FILE (default /opt/glyph-pool/.env)
set -euo pipefail

KEY="${1:?usage: set-env.sh KEY VALUE}"
VALUE="${2-}"
ENV_FILE="${GLYPH_POOL_ENV_FILE:-/opt/glyph-pool/.env}"

[[ "$KEY" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || { echo "set-env: invalid key" >&2; exit 2; }
[[ -f "$ENV_FILE" ]] || { echo "set-env: missing $ENV_FILE" >&2; exit 1; }

MODE="$(stat -c %a "$ENV_FILE")"
DIR="$(dirname "$ENV_FILE")"
TMP="$(mktemp "$DIR/.env.XXXXXX")"
trap 'rm -f "$TMP"' EXIT

if grep -q "^${KEY}=" "$ENV_FILE"; then
  sed "s|^${KEY}=.*|${KEY}=${VALUE}|" "$ENV_FILE" > "$TMP"
else
  cat "$ENV_FILE" > "$TMP"
  printf '%s=%s\n' "$KEY" "$VALUE" >> "$TMP"
fi
chmod "$MODE" "$TMP"
mv "$TMP" "$ENV_FILE"
echo "${KEY}=${VALUE}"
