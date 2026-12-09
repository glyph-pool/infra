# Glyph Pool infrastructure

Docker-first local development and staging scaffold for
[Glyph Pool](https://pool.glyphq.org), a community mining pool for Qubic L1.
Production does not run this compose stack: the web is a Cloudflare Worker at
`https://pool.glyphq.org` and the Bun/Hono pool API runs on the VPS at
`127.0.0.1:4000`, exposed only through the Cloudflare Tunnel hostname
`https://api.pool.glyphq.org`. Caddy here is developer-only. This repository
owns orchestration: compose topology, local Caddy ingress, Cloudflare
Tunnel/R2 guidance, observability, backup and operations documentation.
Application code lives in the sibling repositories.

**Status**: scaffold. Manifests, configuration, and documentation; no
application logic, no running services beyond the standard images, no
fabricated dashboards or alert thresholds.

## Layout

```
infra/
├── compose.yaml                  # postgres, redis, scorer, pool, web, caddy, profiles
├── .env.example                  # every variable, placeholders only
├── Makefile                      # up/down/logs/ps/config/backup
├── caddy/Caddyfile               # local compose ingress (dev only), headers, WS/SSE
├── cloudflare/
│   ├── tunnel.yml.example        # locally-managed tunnel ingress
│   └── README.md                 # DNS, WAF, cache, Turnstile, R2 checklist
├── prometheus/prometheus.yml     # pool + scorer scrape jobs
├── grafana/
│   ├── provisioning/             # datasource + dashboard provider
│   └── dashboards/               # committed dashboard JSON
├── docs/
│   ├── LOCAL_AUTH.md
│   ├── DEPLOY.md
│   ├── CLOUDFLARE.md
│   ├── BACKUP.md
│   ├── OBSERVABILITY.md
│   ├── OPERATIONS.md
│   └── SECURITY.md
└── .github/workflows/ci.yml      # compose, YAML, Caddyfile validation
```

Sibling checkout expected by default:

```
glyph-pool/
├── infra/     # this repository
├── pool/      # API/WS service, port 4000
├── scorer/    # native scoring service, port 4100
├── web/       # SvelteKit web, port 3000
├── miner/
└── protocol/
```

Override `POOL_CONTEXT`, `SCORER_CONTEXT`, and `WEB_CONTEXT` when the other
repositories are elsewhere.

## Quick start

```bash
cp .env.example .env
$EDITOR .env                       # set POSTGRES_PASSWORD, BETTER_AUTH_SECRET, PROVIDER_TOKEN
make config
make up
```

Local surfaces (all loopback):

| Surface | URL |
| --- | --- |
| Web via Caddy | <http://localhost:8080> |
| API via Caddy | <http://api.localhost:8080/healthz> |
| Web direct | <http://127.0.0.1:3000> |
| Pool direct | <http://127.0.0.1:4000/healthz> |
| Scorer direct | <http://127.0.0.1:4100/healthz> |
| Prometheus (profile) | <http://127.0.0.1:9090> |
| Grafana (profile) | <http://127.0.0.1:3001> |

The pool's schema is migrated from the `pool` checkout before first start:

```bash
cd ../pool
bun install --frozen-lockfile
DATABASE_URL='postgres://glyph:<password>@127.0.0.1:5432/glyph_pool' bun run db:migrate
```

Details and production guidance: [`docs/DEPLOY.md`](docs/DEPLOY.md).

## Commands

| Command | Action |
| --- | --- |
| `make up` | Build and start the stack in the background |
| `make down` | Stop containers; named volumes are kept |
| `make logs` | Follow logs for all running services |
| `make ps` | Show service and health status |
| `make config` | Render and validate the compose model |
| `make db-up` | Start Postgres and Redis and wait for health |
| `make db-down` | Stop Postgres and Redis, keeping volumes |
| `make db-migrate` | Run the pool's drizzle migrations against the local database |
| `make backup` | Write a custom-format Postgres dump to `backups/` |

Optional profiles (local parity only):

```bash
docker compose --env-file .env --profile tunnel up -d
docker compose --env-file .env --profile observability up -d
docker compose --env-file .env --profile tunnel --profile observability up -d
```

The `tunnel` profile fronts local Caddy and is not the production deployment
path; the production VPS Tunnel is API-only (see `docs/VPS.md`).

## Ports and environment

| Service | Internal | Published (loopback by default) |
| --- | --- | --- |
| Caddy | 80, 443 | `BIND_ADDR:HTTP_PORT` / `BIND_ADDR:HTTPS_PORT` |
| web | 3000 | `127.0.0.1:3000` |
| pool | 4000 | `127.0.0.1:4000` |
| scorer | 4100 | `127.0.0.1:4100` |
| postgres | 5432 | `127.0.0.1:5432` |
| redis | 6379 | `127.0.0.1:6379` |
| prometheus | 9090 | `127.0.0.1:9090` (profile) |
| grafana | 3000 | `127.0.0.1:3001` (profile) |

Only Caddy follows `BIND_ADDR`; every other published port is hard-coded to
loopback, so `BIND_ADDR=0.0.0.0` exposes the local edge and nothing else. This
is the developer stack. The production VPS publishes no HTTP ports: the pool
listens on `127.0.0.1:4000` and `cloudflared` dials out.

Environment is supplied through `.env` and read by compose interpolation.
`PROVIDER_TOKEN` is the deployment-facing name; it is passed to the pool as
`PROVIDER_API_TOKEN`. `DATABASE_URL` is derived from `POSTGRES_*` inside
compose. Never commit `.env` or real credentials.

## Domains

| Host | Production | Local compose |
| --- | --- | --- |
| `https://pool.glyphq.org` | `glyph-pool-web` Worker | Caddy → `web:3000` (dev only) |
| `https://api.pool.glyphq.org` | Cloudflare Tunnel → `127.0.0.1:4000`; Worker `API_ORIGIN` | Caddy → `pool:4000` (dev only) |

The browser calls same-origin `/api/*` on `pool.glyphq.org`; the Worker proxies
to `API_ORIGIN`. Miner and TUI clients use `wss://api.pool.glyphq.org/gpp/v1`.
Postgres and Redis are never public and are never tunneled.

READMEs and docs never reveal backend vendor endpoints; the mining provider is
configured only through `PROVIDER_BASE_URL`. There is no direct Qubic node
access anywhere in this stack.

## Documentation

- [`docs/LOCAL_AUTH.md`](docs/LOCAL_AUTH.md) — local Postgres/Redis, migrations,
  pool/web startup, signup/signin, same-origin cookies, readiness, admin IDs.
- [`docs/DEPLOY.md`](docs/DEPLOY.md) — bootstrap, migrations, ingress modes,
  scaling, resources, upgrades.
- [`docs/CLOUDFLARE.md`](docs/CLOUDFLARE.md) — DNS, Tunnel, WAF, Turnstile,
  cache, R2, Access.
- [`docs/BACKUP.md`](docs/BACKUP.md) — encrypted dumps to R2, restore drills,
  retention, ledger integrity.
- [`docs/OBSERVABILITY.md`](docs/OBSERVABILITY.md) — metrics, traces, logs,
  dashboards, SLOs.
- [`docs/OPERATIONS.md`](docs/OPERATIONS.md) — provider, SSE, scorer, signer,
  database, and certificate/Tunnel runbooks.
- [`docs/SECURITY.md`](docs/SECURITY.md) — secrets, exposure, signer isolation,
  Access, incident response.

## License

Apache-2.0. See [`LICENSE`](LICENSE).
