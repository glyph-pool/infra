# Glyph Pool infrastructure

Deployment for the Glyph Pool control plane, dashboard and Cloudflare edge.

## Topology

```
Cloudflare edge (pool.glyphq.org)
        │  Cloudflare Tunnel (outbound only)
        ▼
      caddy :8080 ── /api/* ──▶ gateway :8080
        │                     scheduler, verifier, indexer,
        │                     submitter, accounting, payout, governance
        └──────────────▶ web :8080

  postgres :5432     redis :6379     (Docker internal network only)
```

The host exposes **only SSH**. Caddy and `cloudflared` have no published ports; Cloudflare Tunnel
reaches Caddy over the Compose network. Postgres and Redis are never reachable from the host or the
internet.

## One-time server bootstrap

```bash
DEPLOY_PUBKEY="$(cat ~/.ssh/glyph-pool_deploy.pub)" \
  ssh root@HOST 'DEPLOY_PUBKEY="'"$DEPLOY_PUBKEY"'" bash -s' < scripts/bootstrap.sh
```

The script installs Docker, creates the `glyph-pool` deploy user, installs the public key, enables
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

`deploy.sh` updates the image tag in `/opt/glyph-pool/.env`, pulls from GHCR, runs migrations, restarts
the target services and waits for Caddy health. The deploy user must be in the `docker` group.

GitHub Actions in `platform` and `web` build `:sha` and `:latest`, log in to GHCR on the server with the
workflow token, then call `deploy.sh`. `infra` deploys itself by manual `workflow_dispatch` after the
initial image build.

Required repository secrets: `SSH_HOST`, `SSH_USER`, `SSH_PRIVATE_KEY`, `SSH_KNOWN_HOSTS`.

## Cloudflare

The zone `glyphq.org` is on Cloudflare. `pool.glyphq.org` must be a proxied CNAME to the tunnel:

```bash
cf tunnels create --name glyph-pool-prod --config-source cloudflare
cf tunnels token get <tunnel-id>          # store in /opt/glyph-pool/.env
cf tunnels config update <tunnel-id> --body '{"config":{"ingress":[{"hostname":"pool.glyphq.org","service":"http://caddy:8080"},{"service":"http_status:404"}]}}'
cf -z glyphq.org dns records create --body '{"type":"CNAME","name":"pool.glyphq.org","content":"<tunnel-id>.cfargotunnel.com","proxied":true,"ttl":1}'
```

Do not commit the tunnel token, account ID or API token. The current host firewall allows only 22/tcp;
there is no inbound 80/443 path. Cloudflare terminates TLS and the tunnel connects outbound.

## Backups and health

```bash
./scripts/health.sh
./scripts/backup.sh
```

Install a timer for backups before the canary. Restore by stopping the stack, restoring the
`pgdata` volume or `pg_dump`, then starting again. A backup is not verified until a restore has been
rehearsed.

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
