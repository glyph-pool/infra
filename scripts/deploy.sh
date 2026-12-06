#!/usr/bin/env bash
set -euo pipefail

TARGET="${1:-all}"
TAG="${2:-latest}"
SELECTED_SERVICES="${3:-}"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENV_FILE="${GLYPH_POOL_ENV_FILE:-/opt/glyph-pool/.env}"
PLATFORM_SERVICES=(gateway scheduler coordinator verifier indexer submitter accounting payout governance)
AUTH_SRC="${AUTH_SRC:-/opt/glyph-pool/platform-auth-src}"
AUTH_IMAGE="${AUTH_IMAGE:-ghcr.io/glyph-pool/auth}"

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

ensure_auth() {
  # The auth image is small and its source is public, so build it on the host.
  # This keeps the edge independent of GHCR package grants for a second repo.
  if [[ ! -d "$AUTH_SRC/.git" ]]; then
    git clone --depth 1 https://github.com/glyph-pool/platform.git "$AUTH_SRC"
  else
    git -C "$AUTH_SRC" fetch --prune origin
    git -C "$AUTH_SRC" reset --hard origin/main
  fi
  docker build -t "${AUTH_IMAGE}:${TAG}" -t "${AUTH_IMAGE}:latest" "$AUTH_SRC/auth"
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
    ensure_auth
    "${compose[@]}" run --rm migrate
    "${compose[@]}" up -d --no-deps --force-recreate "${PLATFORM_SERVICES[@]}" auth
    "${compose[@]}" up -d --no-deps --force-recreate caddy
    ;;
  services)
    # Incremental deploy: caller passes the exact service names that changed.
    set_env PLATFORM_TAG "$TAG"
    "${compose[@]}" up -d postgres redis
    IFS=',' read -r -a selected <<< "$SELECTED_SERVICES"
    for service in "${selected[@]}"; do
      [[ -n "$service" ]] || continue
      case "$service" in
        gateway|scheduler|coordinator|verifier|indexer|submitter|accounting|payout|governance|auth) ;;
        *) echo "refusing unknown service $service" >&2; exit 2 ;;
      esac
      if [[ "$service" == "auth" ]]; then
        ensure_auth
      else
        "${compose[@]}" pull "$service" || echo "pull $service failed; using local image" >&2
      fi
      "${compose[@]}" up -d --no-deps --force-recreate "$service"
    done
    # Run pending migrations from the dedicated image; no service rebuild needed.
    "${compose[@]}" pull migrate || true
    "${compose[@]}" run --rm migrate
    ;;
  web)
    set_env WEB_TAG "$TAG"
    "${compose[@]}" pull web
    "${compose[@]}" up -d --no-deps --force-recreate web
    "${compose[@]}" up -d --no-deps --force-recreate caddy cloudflared
    ;;
  edge)
    # Config-only deploy: no image pulls, no service restarts beyond the edge.
    "${compose[@]}" up -d --no-deps --force-recreate caddy cloudflared
    ;;
  all)
    set_env PLATFORM_TAG "$TAG"
    # Pull services individually; a package-grant failure on an already-local
    # image must not block a deploy.
    for service in postgres redis gateway scheduler verifier indexer submitter accounting payout governance migrate web; do
      "${compose[@]}" pull "$service" || echo "pull $service failed; using local image" >&2
    done
    ensure_auth
    "${compose[@]}" run --rm migrate || echo "migrate image unavailable; using the last applied schema" >&2
    "${compose[@]}" up -d --remove-orphans
    ;;
  *)
    echo "usage: $0 <platform|services|web|edge|all> <tag>" >&2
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
