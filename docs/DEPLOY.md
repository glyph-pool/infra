# Deploying Glyph Pool

This stack runs the product on one Docker host for **local development and
staging**. Production is split:

- The web is a Cloudflare Worker at `https://pool.glyphq.org`. It proxies
  browser `/api/*` calls to the API origin.
- The Hono pool API runs on the origin VPS at `127.0.0.1:4000`, exposed only
  through a Cloudflare Tunnel hostname `https://api.pool.glyphq.org` (the
  Worker's `API_ORIGIN`).
- PostgreSQL and Redis stay private on the VPS. The local/staging Compose stack also runs the C++
  scorer; the VPS overlay does not start it until an operator deploys the scorer as a private
  service. The payout signer is not implemented.

**Caddy in this repository is for local Docker Compose only.** It is not part
of production and is not deployed to the VPS.

Work on `dev`; deploy only from `main`, after the change is verified locally and
on `dev`.

```
glyph-pool/
├── infra/     # this repo: compose, Caddy, Cloudflare, observability, docs
├── pool/      # API, WebSocket, auth, ledger, provider client
├── scorer/    # C++20 scoring engine (HTTP service)
├── web/       # Next.js frontend (OpenNext Worker in production)
├── miner/     # TUI miner
└── protocol/  # canonical protocol spec, schemas, fixtures
```

## 1. Prerequisites

- Docker Engine 27+ with Compose v2 (the validation uses `docker compose`).
- Sibling repositories checked out next to `infra`, or `POOL_CONTEXT`,
  `SCORER_CONTEXT`, and `WEB_CONTEXT` pointing at them.
- Bun 1.4+ on the workstation that runs database migrations.
- Outbound HTTPS from the host for image pulls, the provider API, the Glyph
  API, and (local direct-TLS only) ACME. The VPS production API needs outbound
  HTTPS for the provider API and for `cloudflared`.

No Qubic node is deployed or contacted anywhere. Mining lifecycle traffic goes
only to `PROVIDER_BASE_URL`. In production, the Worker calls the VPS pool API
through the API Tunnel and the pool calls the provider directly; the origin VPS
hosts the Bun/Hono pool, PostgreSQL and Redis, with the native scorer optional
on the private network when deployed. The scorer is never tunneled while it has
no application authentication. The isolated payout signer is not
implemented. Compose is the local parity stack.

## 2. Environment

```bash
cd infra
cp .env.example .env
openssl rand -base64 48        # BETTER_AUTH_SECRET
openssl rand -hex 24           # POSTGRES_PASSWORD (URL-safe)
$EDITOR .env
```

Required before boot:

- `POSTGRES_PASSWORD`
- `BETTER_AUTH_SECRET` (48 random bytes, base64)
- `PROVIDER_TOKEN` (passed to the pool as `PROVIDER_API_TOKEN`; required for mining and forced by the VPS overlay, optional for an auth-only local data plane)
- `GRAFANA_ADMIN_PASSWORD` when the observability overlay is used

Leave `PROVIDER_BASE_URL=https://provider.example` only while the provider
endpoint is not known; a real deployment must override it. `.env.example`
defaults `NODE_ENV=development` and localhost origins for `make up`; set
`NODE_ENV=production` and HTTPS origins for staging. The VPS overlay forces
production. Never commit `.env`.

Key variables:

| Variable | Purpose |
| --- | --- |
| `NODE_ENV` | `development` for the local compose defaults; `production` for staging/VPS (overlay forces it) |
| `BIND_ADDR` | Local Caddy's bind interface; `127.0.0.1` locally. Unused on the VPS |
| `HTTP_PORT` / `HTTPS_PORT` | Local Caddy host ports. Unused on the VPS |
| `*_HOST_PORT` | Loopback ports for direct service access |
| `PUBLIC_WEB_URL` | Browser-facing Worker origin, `https://pool.glyphq.org`; also the pool's `BETTER_AUTH_URL`/`WEB_ORIGIN` |
| `API_ORIGIN` | Production Worker variable: browser-facing API Tunnel origin, `https://api.pool.glyphq.org` |
| `WEB_API_ORIGIN` | Local compose only: web-to-pool upstream, `http://pool:4000` |
| `PUBLIC_API_BASE_URL` | Optional public task-artifact origin; empty falls back to `API_ORIGIN` |
| `COOKIE_DOMAIN` | Preferred empty (host-only); production accepts only `.pool.glyphq.org` if deliberately sharing |
| `ADMIN_USER_IDS` | Immutable better-auth user IDs granted admin at startup; never usernames |
| `POOL_SITE_ADDRESS` / `API_SITE_ADDRESS` | Local Caddy sites only; unused on the VPS |
| `DATABASE_URL` | Derived in compose from `POSTGRES_*` |
| `REDIS_URL` | `redis://redis:6379/0` inside compose |
| `PROVIDER_*` | `PROVIDER_BASE_URL`/`PROVIDER_API_TOKEN` are live; tenant/timeout/poll knobs are reserved. No node access |
| `GLYPH_API_URL` | Reserved; the current pool config does not read it |
| `SCORER_URL` | Empty by default; base compose uses `http://scorer:4100`, the VPS overlay leaves it unset |
| `R2_*` | Reserved; task artifacts are stored in Postgres today |
| `METRICS_TOKEN` | Bearer token for the pool `/metrics` endpoint |
| `OTEL_*` | Reserved; no OTel SDK is wired |

## 2.1 Production topology and access

| Layer | Runtime | Deploy trigger |
| --- | --- | --- |
| Web | Cloudflare Worker (`web`), custom domain `pool.glyphq.org` | merge to `main` |
| Pool API / WS | Bun/Hono on the origin VPS, `127.0.0.1:4000`, API Tunnel hostname | merge to `main` |
| Scorer | Origin VPS, private interface/network when deployed (not in the VPS overlay, not tunneled) | merge to `main` |
| Payout signer | not implemented | — |
| PostgreSQL / Redis | VPS private network; loopback debug only | migrations on `main` |
| Artifacts | PostgreSQL content-addressed store now; R2 is a target | deploy/release workflow |

There is no Caddy and no public VPS HTTP port in production. The pool API is
reachable only through `cloudflared`; the web is a Worker. Hyperdrive and
Durable Objects are not part of this topology.

Origin host: `root@104.105.20.204` (replace with a non-root deploy user after
bootstrap). Use an SSH key for automation. The root password is bootstrap-only
and must never be committed, pasted into CI, or stored in this repository.

Local deployment credentials belong in `~/.config/glyph-pool/deploy.env`
(mode `0600`), not in `infra/.env`:

```dotenv
DEPLOY_HOST=104.105.20.204
DEPLOY_USER=root
DEPLOY_SSH_KEY_PATH=~/.ssh/glyph-pool-prod
```

Bootstrap only:

```sh
ssh-copy-id -i ~/.ssh/glyph-pool-prod.pub root@104.105.20.204
ssh -i ~/.ssh/glyph-pool-prod root@104.105.20.204 'install -d -m 700 /root/.ssh'
```

After the key works, disable password SSH and create a non-root deploy user. The
production deploy workflow must use the key from GitHub Environment secrets, not
the password.

Cloudflare deployment details are in [CLOUDFLARE.md](CLOUDFLARE.md): the web
Worker, the origin API Tunnel, R2, Turnstile, Access, and WAF/cache policy.

## 3. Local bootstrap

```bash
make config             # render and validate the compose model
make up                 # docker compose up -d --build
make ps
```

On a fresh database the pool needs its schema first; run the migration step below
before the first request. Re-running `make up` after migrating is safe.

For the host-run auth slice (data plane in Docker, pool/web/TUI under Bun), follow
[LOCAL_AUTH.md](LOCAL_AUTH.md). `make db-up` / `make db-down` manage only
Postgres and Redis, and `make db-migrate` runs the pool's migration against the
local database.

Local URLs:

| Surface | URL |
| --- | --- |
| Web via Caddy | <http://localhost:8080> |
| API via Caddy | <http://api.localhost:8080/healthz> |
| Web direct | <http://127.0.0.1:3000> |
| Pool direct | <http://127.0.0.1:4000/healthz> |
| Scorer direct | <http://127.0.0.1:4100/healthz> |
| Postgres | `127.0.0.1:5432` |
| Redis | `127.0.0.1:6379` |

`api.localhost` resolves to loopback on modern browsers and `curl`. The example
`.env` defaults to `PUBLIC_WEB_URL=http://localhost:8080`,
`WEB_API_ORIGIN=http://pool:4000`, `PUBLIC_API_BASE_URL=http://localhost:4000`,
and `NODE_ENV=development`, so browser auth is same-origin through the web
`/api/*` proxy. The local web container calls the pool by service name
(`WEB_API_ORIGIN`); the production Worker uses `API_ORIGIN`. For staging, set
`NODE_ENV=production` and HTTPS origins (`https://pool.glyphq.org`,
`https://api.pool.glyphq.org`) before starting. `PUBLIC_WEB_URL` is the pool's
trusted web origin (`WEB_ORIGIN`) and `BETTER_AUTH_URL`; the Next runtime does
not read an `ORIGIN` variable.

Direct service ports (web, pool, scorer, Postgres, Redis, Prometheus,
Grafana) are hard-coded to loopback; they exist for debugging and host
tooling, not for public exposure. Only Caddy uses `BIND_ADDR`.

## 4. Migrations

The pool owns its schema (Drizzle). The runtime image installs production
dependencies only, so `drizzle-kit` is not present in the pool container. Run
migrations from the pool checkout over the loopback database port:

```bash
cd ../pool
bun install --frozen-lockfile
DATABASE_URL='postgres://glyph:<password>@127.0.0.1:5432/glyph_pool' \
  bun run db:migrate
```

Apply migrations before starting or upgrading the pool, and before adding pool
replicas. From `infra/`, `make db-migrate` performs the same call and derives
`DATABASE_URL` from `infra/.env` unless it is already set. In CI/staging, run
the same command from the release checkout over private connectivity (VPN,
bastion, or a runner with database access). The base compose file has no
long-running migration service by design: migrations are a release step. The VPS overlay defines a
one-shot `migrator` service for the pinned pool image.

If `POSTGRES_PASSWORD` is not URL-safe, percent-encode it in `DATABASE_URL` or
use separate `PG*` variables for psql tooling.

## 5. Health checks

```bash
docker compose --env-file .env ps
curl -fsS http://127.0.0.1:4000/readyz
curl -fsS http://127.0.0.1:4100/healthz
curl -fsS http://127.0.0.1:3000/ -o /dev/null -w '%{http_code}\n'
curl -fsS http://localhost:8080/ -o /dev/null -w '%{http_code}\n'
docker compose --env-file .env exec -T postgres sh -c 'pg_isready -U "$POSTGRES_USER" -d "$POSTGRES_DB"'
docker compose --env-file .env exec -T redis redis-cli ping
```

Base compose healthchecks gate startup: the pool waits for healthy Postgres,
Redis, and scorer, then probes `/readyz`. The VPS overlay removes only the
scorer dependency because no scorer runs there; the pool starts in an explicit
degraded mining state. `make logs` follows all services. Container logs are rotated by the
`json-file` driver (10 MB × 3) so a noisy service cannot fill the disk.

`/healthz` is **liveness only** for the scorer and the pool. The pool's
`/readyz` checks Postgres, that the committed migration journal is applied
exactly, and Redis when configured. Compose and Docker healthchecks for the pool
probe `/readyz`; a 503 means the API must not receive new traffic. The process
also fails closed at startup when Postgres is unreachable.

## 6. Ingress: production Tunnel versus local Caddy

Production uses the origin-only Cloudflare Tunnel described in
[CLOUDFLARE.md](CLOUDFLARE.md): `api.pool.glyphq.org` → `127.0.0.1:4000`. The
web is the Worker at `pool.glyphq.org`. There is no Caddy and no public port on
the VPS, and no direct-ACME path in production.

Local Docker Compose still starts Caddy for developer parity. This is the only
Caddy deployment:

| | Local Caddy (dev only) | Compose `tunnel` profile (dev only) |
| --- | --- | --- |
| Public ports | `BIND_ADDR:HTTP_PORT` (default loopback `8080`) | none |
| TLS | none locally (`http://`) | at Cloudflare edge |
| Site address | `http://pool.glyphq.org`, `http://api.pool.glyphq.org` | Tunnel fronts Caddy |
| Start command | `make up` | `... --profile tunnel up -d` |

Neither row is a production deployment. Set `CLOUDFLARE_TUNNEL_TOKEN` only for
the local compose tunnel profile, and never reuse it for the VPS API Tunnel.
On the VPS, follow `docs/VPS.md`: run the pool container from the pinned digest,
run `cloudflared` as a host service, and do not start Caddy or `web`.

Data-plane ports stay on loopback in every mode; verify the host firewall does
not forward 3000/4000/4100/5432/6379.

## 7. Staging and production

Use a separate host (or at least a separate compose project) per staging
environment:

```bash
docker compose -p glyph-pool-staging --env-file .env.staging up -d --build
```

Each project gets its own networks and volumes. Never share the Postgres volume
between environments, and use distinct provider tenants and R2 buckets where
possible. A staging `.env.staging` must set `NODE_ENV=production` plus HTTPS
origins; otherwise the pool runs in local development mode. Staging compose is
not the production topology.

Production checklist:

- Web Worker custom domain `pool.glyphq.org`; `API_ORIGIN` points at the API
  Tunnel hostname. No Caddy on the VPS and no public VPS HTTP port.
- `NODE_ENV=production` (the VPS overlay sets it), HTTPS origins, and a real
  provider base URL; never deploy the localhost example values.
- Pool API deployed from `main` by pinned image digest, migrations applied once,
  and the rollback release file retained (`docs/VPS.md`).
- Real provider base URL/token/tenant; no placeholder values.
- Browser auth is same-origin through the web `/api/*` proxy. Keep
  `COOKIE_DOMAIN` empty so the session cookie is host-only. If an operator
  deliberately shares it with the API host, only `.pool.glyphq.org` is accepted;
  never `.glyphq.org`. `Secure` cookies require HTTPS, which the Worker and
  Tunnel provide.
- Turnstile site key and secret configured from the same widget and rotated
  together. Production rejects a partial pair unless `TURNSTILE_OPT_OUT=true`.
- R2 buckets created with scoped tokens when release/backup use begins; the
  current pool serves task artifacts from Postgres and does not read R2 yet.
- The payout signer is not implemented. Do not set a placeholder signer URL;
  leave `PAYOUT_SIGNER_*` empty and add it only with a real isolated service.
  No key material belongs in `.env`.
- Backups running (`docs/BACKUP.md`) and a restore drill completed.
- Observability overlay enabled and scraped, or the host metrics path otherwise
  monitored (`docs/OBSERVABILITY.md`).
- Host time sync (chrony/systemd-timesyncd) — auth and provider signatures
  depend on it.

## 8. Scaling (local compose)

Postgres and Redis are single-writer in this compose model. Pool and scorer are
stateless processes and can be replicated behind local Caddy. This section
describes the local/staging Docker model only; the production VPS API currently
runs a single pool container whose Docker healthcheck probes `/readyz`.

Published ports prevent replicas from sharing a host port. Remove them in an
override before scaling:

```yaml
# compose.scale.yaml — only for hosts that do not need direct access
services:
  pool:
    ports: !reset []
  scorer:
    ports: !reset []
```

```bash
docker compose --env-file .env \
  -f compose.yaml -f compose.scale.yaml \
  up -d --scale pool=3 --scale scorer=2
```

- Caddy reaches `pool:4000` and `web:3000` by service name on the backend
  network; Docker DNS load-balances new connections.
- WebSocket sessions are long-lived. Reconnects may land on another replica, so
  session state, assignments, and idempotency keys must live in Postgres/Redis,
  not process memory. The pool already treats Redis as shared state.
- Run migrations once, before scaling or rolling the pool.
- The scorer is CPU-bound and stateless; scale it by benchmark, not by guess.
  Keep pool `SCORER_TIMEOUT_MS` above the scorer's p99 scoring time.
- Postgres/Redis vertical scaling and managed failover are covered in
  `docs/OPERATIONS.md`.

## 9. Resource guidance

Starting points for a single-host deployment; measure before committing.

| Component | vCPU | RAM | Notes |
| --- | --- | --- | --- |
| Caddy + cloudflared (local compose only) | 1–2 | 1–2 GB | Dev parity; not on the VPS |
| web | — | — | Cloudflare Worker; no VPS allocation |
| pool | 2–4 | 4–8 GB | Provider/SSE/WebSocket connections; per replica |
| scorer | 2–4 | 2–4 GB | CPU-bound; benchmark with real ANN sizes |
| Postgres | 2–4 | 8–16 GB | Fast SSD; size disk for ledger growth + backups |
| Redis | 1 | 2 GB | AOF on; shared auth rate-limit windows |
| Prometheus/Grafana | 2 | 4 GB | Retention 15d default |

Disk: allow at least 2× current database size for dumps and restore headroom.
Scorer memory scales with the largest ANN/task, not with share volume.

## 10. Upgrade and rollback

### VPS pool API (production)

Production images are built and published by CI, then **pinned by digest per
release**. Never deploy a floating tag. Keep the current `POOL_IMAGE` and
`POOL_MIGRATOR_IMAGE` digests in `.env.release` and a dated copy per release so
the previous version is always available to roll back to. The full procedure is
in [`VPS.md`](VPS.md#upgrade-and-rollback); the summary is:

1. Take an encrypted Postgres backup and copy it off-host; record the current
   release file and digests.
2. Review migrations. Migrations are forward-only; use expand/contract so the
   previous API image remains compatible during the upgrade.
3. Write the new release file with pinned digests, pull both images, and verify
   the digests match.
4. Run the new `migrator` once (`run --rm migrator`) and require exit status 0.
5. Recreate the API: `up -d --no-build pool`.
6. Gate on `/readyz` (Postgres, migration journal, Redis), Postgres `pg_isready`, Redis `PONG`,
   `/v1/public/status`, a canary sign-in, and the Tunnel path
   `https://pool.glyphq.org/api/auth/get-session`.
7. Roll back by stopping the pool and starting the previous release file's
   digest. If the failed release made a schema change the previous image cannot
   handle, restore the pre-upgrade backup first; do not run old code against an
   incompatible schema.

### Local Docker Compose (dev only)

1. Back up the database (`make backup`) and copy the dump off-host.
2. Pull the new sibling checkouts, review migrations, run `db:migrate`.
3. `docker compose --env-file .env up -d --build`.
4. Watch `make ps`, health endpoints, and logs until stable.
5. Keep the previous checkout/image available for rollback.

This build-on-host loop is for local/staging only. Production never rebuilds on
the VPS.

## 11. Shutdown

```bash
make down                  # stop and remove containers, keep volumes
docker compose --env-file .env down   # same
```

`docker compose down -v` also deletes Postgres, Redis, Caddy, and Grafana data.
Never run it on a host that has not been backed up.
