# Glyph Pool infrastructure

Deployment for the Glyph Pool control plane, dashboard and Cloudflare edge.

## Topology

```
Cloudflare edge: pool.glyphq.org          ops.pool.glyphq.org (operator console)
        │  Cloudflare Tunnel (outbound only)          │
        ▼                                             ▼
      caddy :8080 ── /api/* ──▶ gateway :8080      web :3000
        │                     scheduler, verifier, indexer,
        │                     submitter, accounting, payout, governance
        └──────────────▶ web :3000

  postgres :5432     redis :6379     (Docker internal network only)
  caddy :9090                          (internal metrics/status only)
```

`ops.pool.glyphq.org` is a host route in the same Caddy listener: every path on
that host, including `/api/app/*` and `/api/auth/*`, goes to `web:3000`. It never
reaches the public API gateway, accounting, payout, governance or indexer routes.
The Next.js app enforces the `OPS_ALLOWED_USERS` allowlist server-side and
returns 404/403 before serving operator data.

The host exposes **only SSH**. Caddy and `cloudflared` have no published ports; Cloudflare Tunnel
reaches Caddy over the Compose network. Postgres and Redis are never reachable from the host or the
internet.

## One-time server bootstrap

```bash
DEPLOY_PUBKEY="$(cat ~/.ssh/deploy_key.pub)" \
  ssh root@HOST 'DEPLOY_PUBKEY="'"$DEPLOY_PUBKEY"'" bash -s' < scripts/bootstrap.sh
```

The script installs Docker, creates the `glyphpool` deploy user, installs the public key, enables
UFW with SSH only, disables password SSH, and clones this repository to `/opt/glyph-pool/app`.
It creates `/opt/glyph-pool/.env` with generated database/Redis/admin secrets if absent.

## Environment

Secrets live only in `/opt/glyph-pool/.env` (mode 0600), never in git or Actions logs.

| Key | Purpose |
|---|---|
| `POSTGRES_PASSWORD` | Postgres role password |
| `REDIS_PASSWORD` | Redis `requirepass` |
| `ADMIN_TOKEN` | operator/admin API bearer token |
| `PROVIDER_TOKEN` | partner token; empty until Phase 0 access is confirmed |
| `CLOUDFLARE_TUNNEL_TOKEN` | tunnel connector token |
| `PLATFORM_TAG`, `WEB_TAG` | immutable image tags set by deploys |
| `OPS_ALLOWED_USERS` | comma-separated BetterAuth usernames/emails allowed into `ops.pool.glyphq.org`; empty denies everyone |
| `BETTER_AUTH_TRUSTED_ORIGINS` | comma-separated origins allowed to sign in; must include both `https://pool.glyphq.org` and `https://ops.pool.glyphq.org` |

`PROVIDER_TOKEN` is read by the submitter only in the target design. The scaffold does not make
upstream calls.

## Deploy

```bash
# on the server
cd /opt/glyph-pool/app
./scripts/deploy.sh platform <sha>
./scripts/deploy.sh web <sha>
./scripts/deploy.sh all <sha>
```

`deploy.sh` updates the image tag in `/opt/glyph-pool/.env`, pulls from GHCR, runs migrations, recreates
the target services and waits for Caddy health, web `/api/app/health` and the pool `/health` route.
Deploys take a lock next to the env file (`.env.lock`), so a platform, web and infra deploy cannot
overlap and race the same container. Each recreated service removes any leftover container for that
service first (including ones under a stale Compose project prefix), so a container-name mismatch
does not fail the deploy. The deploy user must be in the `docker` group.

GitHub Actions in `platform` and `web` build `:sha` and `:latest`, log in to GHCR on the server with the
workflow token, then call `deploy.sh`. `infra` deploys itself by manual `workflow_dispatch` after the
initial image build.

Required repository secrets: `SSH_HOST`, `SSH_USER`, `SSH_PRIVATE_KEY`, `SSH_KNOWN_HOSTS`.

## Cloudflare

The zone `glyphq.org` is on Cloudflare. Both `pool.glyphq.org` and
`ops.pool.glyphq.org` must be proxied CNAMEs to the same tunnel:

```bash
cf tunnels create --name glyph-pool-prod --config-source cloudflare
cf tunnels token get <tunnel-id>          # store in /opt/glyph-pool/.env
cf tunnels config update <tunnel-id> --body '{"config":{"ingress":[
  {"hostname":"pool.glyphq.org","service":"http://caddy:8080"},
  {"hostname":"ops.pool.glyphq.org","service":"http://caddy:8080"},
  {"service":"http_status:404"}
]}}'
cf -z glyphq.org dns records create --body '{"type":"CNAME","name":"pool.glyphq.org","content":"<tunnel-id>.cfargotunnel.com","proxied":true,"ttl":1}'
cf -z glyphq.org dns records create --body '{"type":"CNAME","name":"ops.pool.glyphq.org","content":"<tunnel-id>.cfargotunnel.com","proxied":true,"ttl":1}'
```

Both hostnames point at `caddy:8080`; Caddy splits them by `Host`. Never point a
tunnel ingress at `web:3000` directly and never add the `:9090` listener to an
ingress. The operator console stays private through the app's server-side
allowlist: set `OPS_ALLOWED_USERS` and add `https://ops.pool.glyphq.org` to
`BETTER_AUTH_TRUSTED_ORIGINS` in `/opt/glyph-pool/.env` before creating the
`ops.pool.glyphq.org` DNS record, and verify unauthenticated requests return
404/403, never data. Existing `.env` files keep their old value, so update them
explicitly; the Compose defaults only apply when the key is absent.
Optionally add a Cloudflare Access application for `ops.pool.glyphq.org` as an
edge-level second factor; it is configured in Cloudflare, not in this repo.

Do not commit the tunnel token, account ID or API token. The current host firewall allows only 22/tcp;
there is no inbound 80/443 path. Cloudflare terminates TLS and the tunnel connects outbound.

## Backups and restore

```bash
./scripts/health.sh
./scripts/backup.sh            # one dump now
./scripts/restore-verify.sh    # restore newest dump into a disposable container
sudo ./scripts/install-backup-timer.sh
```

`backup.sh` writes `glyph-pool-<UTC>.sql.gz` plus a `.sha256` sidecar to
`/opt/glyph-pool/backups`, checks the gzip and pg_dump completion marker,
applies retention (`BACKUP_KEEP_DAYS`, `BACKUP_KEEP_MIN`), runs an optional
off-host hook, and atomically writes `/opt/glyph-pool/state/backup-status.json`.
The timer installs a daily backup at 03:15 UTC and a weekly restore test on
Sunday 04:30 UTC. Off-host settings live in `/etc/glyph-pool/backup.env`.

`restore-verify.sh` starts a throwaway `postgres:16-alpine` container with
`--network none`, restores the dump, checks the ledger invariant and table
integrity, compares row counts with the live database, and writes
`/opt/glyph-pool/state/restore-verify-status.json`. It never touches the
production database or volume. See `docs/10-runbooks.md#backup-restore` for
RPO/RTO and the manual restore procedure.

## Observability (optional)

The Rust services already expose `/healthz`, `/readyz` and `/metrics` on the
Compose network. `Caddyfile` adds an internal `:9090` listener that proxies
`/metrics/<service>` and `/status`; it is never published to the host and must
never be added to a Cloudflare tunnel ingress.

The Prometheus profile is optional because the single host may not have the
headroom:

```bash
free -m  | awk 'NR==2 {print "MemAvailable MiB:", $7}'
df -Pm /opt/glyph-pool | awk 'NR==2 {print "free MiB:", $4}'
# Require roughly >1.5 GiB MemAvailable and >5 GiB free.
docker compose --env-file /opt/glyph-pool/.env up -d --no-deps --force-recreate caddy
make obs-up          # docker compose -f docker-compose.yml -f docker-compose.observability.yml --profile observability up -d
make obs-logs
make obs-down
```

It starts Prometheus, Alertmanager, blackbox/postgres/redis/node exporters and
the small `glyph-exporter`. See `docs/09-observability.md` for the metric
catalog, SLOs, exact verification commands, sizing guard and gaps, and
`docs/10-runbooks.md` for incident procedures. Do not claim alerting is live
until `prometheus` and `alertmanager` are running and `ALERT_WEBHOOK_URL` is
set.

## Rollback

`deploy.sh` accepts any previously pushed image tag:

```bash
./scripts/deploy.sh platform <previous-sha>
./scripts/deploy.sh web <previous-sha>
```

Migrations are forward-only. A rollback across a destructive migration requires a database restore.

## Scope

This is a deployable scaffold, not a production miner. The gateway is in-memory; the verifier returns
501; the submitter does not call provider; payout has no signer. Those are deliberate Phase 0/1 gates in
`docs/06-roadmap.md`. Do not point real mining rewards at it until the canary and verifier gates pass.
