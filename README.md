# Glyph Pool infrastructure

Docker-first local development and staging stack for
[Glyph Pool](https://pool.glyphq.org), a community mining pool for Qubic L1.
The production target does not run this compose stack as-is: the web is a Cloudflare Worker at
`https://pool.glyphq.org` and the Bun/Hono pool API is intended to run on the VPS at
`127.0.0.1:4000`, exposed only through a Cloudflare Tunnel hostname
`https://api.pool.glyphq.org`. Caddy here is developer-only. This repository
owns orchestration: compose topology, local Caddy ingress, Cloudflare
Tunnel/R2 guidance, observability, backup and operations documentation.
Application code lives in the sibling repositories.

**Status**: orchestration implemented for the local/staging stack and the API-only VPS
topology. `compose.yaml` builds and runs Postgres, Redis, the scorer, the pool API, the web app,
and Caddy; the tunnel profile and the observability overlay are opt-in. `compose.vps.yaml` exposes
only the data plane, the pool, and the one-shot migrator by default. The pool API and scorer are
live on the VPS (`docs/VPS.md`); this repository contains no deploy automation and no production
credentials. No fabricated dashboards, alert rules, or SLO numbers ship here. The
pool and scorer expose `/metrics`; the scorer also exposes `/healthz` and
`/readyz`. The payout signer is not implemented.

## Layout

```
infra/
├── compose.yaml                  # postgres, redis, scorer, pool, web, caddy
├── compose.vps.yaml              # API-only overlay: data plane, pool, migrator
├── compose.release.yaml          # pins pool/migrator images by digest (VPS)
├── compose.observability.yaml    # Prometheus + Grafana overlay
├── compose.scale.yaml            # removes published ports for local replicas
├── .env.example                  # every variable, placeholders only
├── Makefile                      # up/down/logs/config/validate/obs/backup/restore/db
├── caddy/Caddyfile               # local compose ingress (dev only), headers, WS/SSE
├── cloudflare/
│   ├── tunnel.yml.example        # locally-managed tunnel ingress
│   └── README.md                 # DNS, WAF, cache, Turnstile, R2 checklist
├── prometheus/prometheus.yml     # pool (bearer) + scorer scrape jobs
├── grafana/
│   ├── provisioning/             # datasource + dashboard provider
│   └── dashboards/               # dashboard JSON (empty until a baseline exists)
├── docs/
│   ├── LOCAL_AUTH.md
│   ├── DEPLOY.md
│   ├── VPS.md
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
├── web/       # Next.js web (OpenNext on Cloudflare), port 3000
├── miner/     # TUI miner: Linux x86_64 and Windows x64 only; not run by this stack
└── protocol/
```

Override `POOL_CONTEXT`, `SCORER_CONTEXT`, and `WEB_CONTEXT` when the other
repositories are elsewhere.

## Quick start

```bash
cp .env.example .env
$EDITOR .env                       # set POSTGRES_PASSWORD, BETTER_AUTH_SECRET, PROVIDER_TOKEN
make config
make db-up                         # Postgres + Redis, waiting for health
make db-migrate                    # requires Bun and the sibling pool checkout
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
| Prometheus (observability overlay) | <http://127.0.0.1:9090> |
| Grafana (observability overlay) | <http://127.0.0.1:3001> |

`make db-migrate` runs the pool's Drizzle migrations from the sibling checkout;
`make up` after it is safe. Equivalent manual command:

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
| `make config` | Render and validate base, VPS, release, observability, scale, and tunnel models |
| `make validate` | Static CI-equivalent checks: compose models, env coverage, release pins, Prometheus, Caddy |
| `make smoke` | Probe the local loopback pool/scorer/web; never the production host |
| `make obs-up` | Start Prometheus and Grafana with the observability overlay |
| `make obs-down` | Stop the observability containers, keeping volumes |
| `make db-up` | Start Postgres and Redis and wait for health |
| `make db-down` | Stop Postgres and Redis, keeping volumes |
| `make db-migrate` | Run the pool's drizzle migrations against the local database |
| `make backup` | Write a verified custom-format dump plus `.toc`/`.sha256` to `backups/` |
| `make backup-verify` | Check an existing dump with `pg_restore --list` |
| `make restore` | Destructively restore a dump (requires `CONFIRM=yes`, pool stopped) |

Optional layers (local parity only):

```bash
# Developer tunnel in front of local Caddy.
docker compose --env-file .env --profile tunnel up -d

# Prometheus + Grafana (set GRAFANA_ADMIN_PASSWORD and METRICS_TOKEN in .env).
make obs-up
# equivalent: docker compose --env-file .env \
#   -f compose.yaml -f compose.observability.yaml up -d prometheus grafana
```

The `tunnel` profile fronts local Caddy and is not the production deployment
path; the production VPS Tunnel is API-only (see `docs/VPS.md`). The
observability overlay is separate because Grafana requires an operator
password that the API-only VPS stack does not use.

## Ports and environment

| Service | Internal | Published (loopback by default) |
| --- | --- | --- |
| Caddy | 80, 443 | `BIND_ADDR:HTTP_PORT` / `BIND_ADDR:HTTPS_PORT` |
| web | 3000 | `127.0.0.1:3000` |
| pool | 4000 | `127.0.0.1:4000` |
| scorer | 4100 | `127.0.0.1:4100` |
| postgres | 5432 | `127.0.0.1:5432` |
| redis | 6379 | `127.0.0.1:6379` |
| prometheus | 9090 | `127.0.0.1:9090` (overlay) |
| grafana | 3000 | `127.0.0.1:3001` (overlay) |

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
- [`docs/VPS.md`](docs/VPS.md) — production VPS API layout, pinned releases,
  migrations, Tunnel, upgrade, and rollback.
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
