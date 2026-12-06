#!/usr/bin/env bash
set -euo pipefail

TARGET="${1:-all}"
TAG="${2:-latest}"
SELECTED_SERVICES="${3:-}"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENV_FILE="${GLYPH_POOL_ENV_FILE:-/opt/glyph-pool/.env}"
PLATFORM_SERVICES=(gateway scheduler coordinator verifier indexer submitter accounting payout governance)
ALL_SERVICES=(postgres redis migrate "${PLATFORM_SERVICES[@]}" auth web caddy cloudflared)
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

# Platform, web and infra CI all run this script against the same Compose
# project. Concurrent runs race each other removing and creating the same
# container ("No such container: <id>") and rewrite .env at the same time.
# Serialize them; a second workflow waits instead of corrupting the deploy.
if command -v flock >/dev/null 2>&1; then
  LOCK_FILE="${GLYPH_POOL_DEPLOY_LOCK:-${ENV_FILE}.lock}"
  if ! exec 9>"$LOCK_FILE"; then
    echo "cannot open deploy lock $LOCK_FILE" >&2
    exit 2
  fi
  if ! flock -w 600 9; then
    echo "another deploy is running (lock: $LOCK_FILE)" >&2
    exit 1
  fi
fi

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

reconcile_service() {
  # A project rename (abysspool -> glyph-pool) or a failed recreate leaves
  # containers for the same Compose service under a stale prefix or under no
  # managed name. Remove every container that looks like this service before
  # creating it, so a name mismatch can never block the deploy.
  local service="$1" id project name
  while IFS='|' read -r id project name; do
    [[ -n "$id" ]] || continue
    [[ "$name" =~ -${service}-[0-9]+$ ]] || continue
    echo "reconcile: removing ${service} container ${name} (project=${project:-unmanaged})" >&2
    docker rm -f "$id" >/dev/null 2>&1 || true
  done < <(
    {
      docker ps -a --format '{{.ID}}|{{.Label "com.docker.compose.project"}}|{{.Names}}' \
        --filter "label=com.docker.compose.service=${service}"
      docker ps -a --format '{{.ID}}|{{.Label "com.docker.compose.project"}}|{{.Names}}' \
        --filter "name=-${service}-"
    } | sort -u
  )
}

recreate() {
  # Replace `up --force-recreate`, whose remove-by-ID step is what raced and
  # failed. Explicit removal plus a plain create is idempotent and retryable.
  local service
  for service in "$@"; do
    reconcile_service "$service"
    if ! "${compose[@]}" up -d --no-deps "$service"; then
      echo "compose up $service failed; reconciling and retrying" >&2
      reconcile_service "$service"
      "${compose[@]}" up -d --no-deps "$service"
    fi
  done
}

converge_all() {
  if ! "${compose[@]}" up -d --remove-orphans; then
    echo "compose up failed; reconciling service containers and retrying" >&2
    local service
    for service in "${ALL_SERVICES[@]}"; do
      reconcile_service "$service"
    done
    "${compose[@]}" up -d --remove-orphans
  fi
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
    recreate "${PLATFORM_SERVICES[@]}" auth
    recreate caddy
    ;;
  services)
    # Incremental deploy: caller passes the exact service names that changed.
    if [[ -z "${SELECTED_SERVICES//,/}" ]]; then
      echo "no services selected; nothing to deploy"
      exit 0
    fi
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
      recreate "$service"
    done
    # Run pending migrations from the dedicated image; no service rebuild needed.
    "${compose[@]}" pull migrate || true
    "${compose[@]}" run --rm migrate
    ;;
  web)
    set_env WEB_TAG "$TAG"
    "${compose[@]}" pull web
    recreate web caddy cloudflared
    ;;
  edge)
    # Config-only deploy: no image pulls, no service restarts beyond the edge.
    recreate caddy cloudflared
    ;;
  all)
    set_env PLATFORM_TAG "$TAG"
    # Pull services individually; a package-grant failure on an already-local
    # image must not block a deploy.
    for service in postgres redis "${PLATFORM_SERVICES[@]}" migrate web; do
      "${compose[@]}" pull "$service" || echo "pull $service failed; using local image" >&2
    done
    ensure_auth
    "${compose[@]}" run --rm migrate || echo "migrate image unavailable; using the last applied schema" >&2
    converge_all
    # Apply Caddyfile changes even when only the volume content changed.
    recreate caddy cloudflared
    ;;
  *)
    echo "usage: $0 <platform|services|web|edge|all> <tag>" >&2
    exit 2
    ;;
esac

"${compose[@]}" ps

# A deploy is healthy only when the edge container is actually healthy, web is
# serving its health route through Caddy, and the public pool /health route
# answers. Compose's running state and Caddy's static /health alone cannot
# catch a dead web container.
health_ok=0
for _ in $(seq 1 60); do
  caddy_id="$("${compose[@]}" ps -q caddy 2>/dev/null | head -n 1 || true)"
  caddy_state=""
  if [[ -n "$caddy_id" ]]; then
    caddy_state="$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "$caddy_id" 2>/dev/null || true)"
  fi
  if [[ "$caddy_state" == "healthy" ]] \
    && "${compose[@]}" ps --services --filter status=running 2>/dev/null | grep -qx web \
    && "${compose[@]}" exec -T caddy wget -qO- -T 5 http://127.0.0.1:8080/health 2>/dev/null | grep -q ok \
    && "${compose[@]}" exec -T caddy wget -qO- -T 5 http://127.0.0.1:8080/api/app/health 2>/dev/null | grep -Eq '"ok"[[:space:]]*:[[:space:]]*true'; then
    if [[ "$CHECK_API" == "0" ]] \
      || "${compose[@]}" exec -T caddy wget -qO- -T 5 http://127.0.0.1:8080/api/v1/pool/summary 2>/dev/null | grep -q '"mode"'; then
      health_ok=1
      break
    fi
  fi
  sleep 2
done

if [[ "$health_ok" != "1" ]]; then
  echo "health: failed (caddy, web, or pool /health)" >&2
  "${compose[@]}" ps >&2
  exit 1
fi
echo "health: caddy, web and pool /health ok"
