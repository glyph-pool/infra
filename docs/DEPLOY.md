# Deploying Glyph Pool

This stack runs the whole product on one Docker host for **local development and
staging**. Production is split: the web app and Hono pool API run on Cloudflare
Workers, while the scorer and payout signer run on the origin VPS. Each service
is an independent repository built from a sibling checkout.

Work on `dev`; deploy only from `main`, after the change is verified locally and
on `dev`.

```
glyph-pool/
├── infra/     # this repo: compose, Caddy, Cloudflare, observability, docs
├── pool/      # API, WebSocket, auth, ledger, provider client
├── scorer/    # C++20 scoring engine (HTTP service)
├── web/       # SvelteKit frontend
├── miner/     # TUI miner
└── protocol/  # canonical protocol spec, schemas, fixtures
```

## 1. Prerequisites

- Docker Engine 27+ with Compose v2 (the validation uses `docker compose`).
- Sibling repositories checked out next to `infra`, or `POOL_CONTEXT`,
  `SCORER_CONTEXT`, and `WEB_CONTEXT` pointing at them.
- Bun 1.4+ on the workstation that runs database migrations.
- Outbound HTTPS from the host for image pulls, the provider API, the Glyph
  API, and (direct mode) ACME.

No Qubic node is deployed or contacted anywhere. Mining lifecycle traffic goes
only to `PROVIDER_BASE_URL`. In production, the web and pool Workers call the
provider directly; the origin VPS hosts the native scorer and the isolated payout
signer behind a private Cloudflare Tunnel. Compose is the local parity stack.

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
- `PROVIDER_TOKEN` (passed to the pool as `PROVIDER_API_TOKEN`)
- `GRAFANA_ADMIN_PASSWORD` when the observability profile is used

Leave `PROVIDER_BASE_URL=https://provider.example` only while the provider
endpoint is not known; a real deployment must override it. Never commit `.env`.

Key variables:

| Variable | Purpose |
| --- | --- |
| `BIND_ADDR` | Caddy's public bind interface; `127.0.0.1` locally |
| `HTTP_PORT` / `HTTPS_PORT` | Host ports mapped to Caddy 80/443 |
| `*_HOST_PORT` | Loopback ports for direct service access |
| `PUBLIC_WEB_URL` / `PUBLIC_API_BASE_URL` | Canonical browser/API origins |
| `POOL_SITE_ADDRESS` / `API_SITE_ADDRESS` | Caddy site addresses (`http://` behind Tunnel) |
| `DATABASE_URL` | Derived in compose from `POSTGRES_*` |
| `REDIS_URL` | `redis://redis:6379/0` inside compose |
| `PROVIDER_*` | Provider lifecycle API; no node access |
| `GLYPH_API_URL` | Read-only network data (`https://api.glyphq.org`) |
| `SCORER_URL` | `http://scorer:4100` |
| `R2_*` | Object storage endpoint, scoped keys, buckets |
| `METRICS_TOKEN` | Bearer token for the pool `/metrics` endpoint |
| `OTEL_*` | Tracing export; disabled unless configured |

## 2.1 Production topology and access

| Layer | Runtime | Deploy trigger |
| --- | --- | --- |
| Web | Cloudflare Worker (`web`) | merge to `main` |
| Pool API / WS | Cloudflare Worker + Durable Objects (`pool`) | merge to `main` |
| Scorer | Origin VPS, private Tunnel | merge to `main` |
| Payout signer | Origin VPS, isolated process | manual approval on `main` |
| PostgreSQL | Managed Postgres or VPS Postgres via Hyperdrive | migrations on `main` |
| Artifacts | R2 | deploy/release workflow |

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

Cloudflare deployment details are in [CLOUDFLARE.md](CLOUDFLARE.md): Workers,
Durable Objects, Hyperdrive, R2, Turnstile, and the private scorer tunnel.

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

`api.localhost` resolves to loopback on modern browsers and `curl`. If the web
app must call the local API in the browser, set both
`PUBLIC_WEB_URL=http://localhost:8080` and
`PUBLIC_API_BASE_URL=http://api.localhost:8080` in `.env`, then rebuild the web
image (`docker compose --env-file .env build web`) and restart pool/web.
`PUBLIC_API_BASE_URL` is compiled into the bundle; `PUBLIC_WEB_URL` becomes the
web `ORIGIN` and the pool's trusted web origin.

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
bastion, or a runner with database access). There is no migration service in
compose by design: migrations are a release step, not a long-running container.

If `POSTGRES_PASSWORD` is not URL-safe, percent-encode it in `DATABASE_URL` or
use separate `PG*` variables for psql tooling.

## 5. Health checks

```bash
docker compose --env-file .env ps
curl -fsS http://127.0.0.1:4000/healthz
curl -fsS http://127.0.0.1:4100/healthz
curl -fsS http://127.0.0.1:3000/ -o /dev/null -w '%{http_code}\n'
curl -fsS http://localhost:8080/ -o /dev/null -w '%{http_code}\n'
docker compose --env-file .env exec -T postgres sh -c 'pg_isready -U "$POSTGRES_USER" -d "$POSTGRES_DB"'
docker compose --env-file .env exec -T redis redis-cli ping
```

Compose healthchecks gate startup: the pool waits for healthy Postgres, Redis,
and scorer. `make logs` follows all services. Container logs are rotated by the
`json-file` driver (10 MB × 3) so a noisy service cannot fill the disk.

## 6. Tunnel versus direct

| | Cloudflare Tunnel (recommended) | Direct |
| --- | --- | --- |
| Public ports | none | 80/tcp, 443/tcp, 443/udp |
| TLS | at Cloudflare edge | Caddy ACME |
| Caddy site address | `http://...` | `https://...` |
| `BIND_ADDR` | `127.0.0.1` | `0.0.0.0` |
| `HTTP_PORT` / `HTTPS_PORT` | `8080` / `8443` | `80` / `443` |
| Start command | `... --profile tunnel up -d` | `... up -d` |

Tunnel mode: follow `docs/CLOUDFLARE.md`, set `CLOUDFLARE_TUNNEL_TOKEN`, and
keep Caddy off the public interface. Direct mode: open 80/443 in the host
firewall, point A/AAAA records at the host, and set the site addresses to
`https://`. Issue the first certificate with the records DNS-only (or via
DNS-01/Cloudflare Origin CA), then enable the proxy with Full (strict). Keep
records proxied afterwards for WAF and rate limits. Data-plane ports stay on
loopback even with `BIND_ADDR=0.0.0.0`; still verify the host firewall does not
forward 3000/4000/4100/5432/6379.

## 7. Staging and production

Use a separate host (or at least a separate compose project) per environment:

```bash
docker compose -p glyph-pool-staging --env-file .env.staging up -d --build
```

Each project gets its own networks and volumes. Never share the Postgres volume
between environments, and use distinct provider tenants and R2 buckets where
possible.

Production checklist:

- `BIND_ADDR=127.0.0.1` with Tunnel, or strict host firewall in direct mode.
- Real provider base URL/token/tenant; no placeholder values.
- `COOKIE_DOMAIN=.glyphq.org` so web and API share session cookies; `Secure`
  cookies require HTTPS, which both ingress modes provide.
- Turnstile site/secret keys configured.
- R2 buckets created and scoped tokens installed.
- `PAYOUT_SIGNER_URL` points at the isolated signer; no key material in `.env`.
- Backups running (`docs/BACKUP.md`) and a restore drill completed.
- Observability profile enabled and scraped (`docs/OBSERVABILITY.md`).
- Host time sync (chrony/systemd-timesyncd) — auth and provider signatures
  depend on it.

## 8. Scaling

Postgres and Redis are single-writer in this compose model. Pool and scorer are
stateless processes and can be replicated behind Caddy.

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
| Caddy + cloudflared | 1–2 | 1–2 GB | Network-bound |
| web | 1–2 | 1–2 GB | SSR plus static |
| pool | 2–4 | 4–8 GB | Provider/SSE/WebSocket connections; per replica |
| scorer | 2–4 | 2–4 GB | CPU-bound; benchmark with real ANN sizes |
| Postgres | 2–4 | 8–16 GB | Fast SSD; size disk for ledger growth + backups |
| Redis | 1 | 2 GB | AOF on; sessions, leases, fan-out |
| Prometheus/Grafana | 2 | 4 GB | Retention 15d default |

Disk: allow at least 2× current database size for dumps and restore headroom.
Scorer memory scales with the largest ANN/task, not with share volume.

## 10. Upgrade and rollback

1. Back up the database (`make backup`) and copy the dump off-host.
2. Pull the new sibling checkouts, review migrations, run `db:migrate`.
3. `docker compose --env-file .env up -d --build`.
4. Watch `make ps`, health endpoints, and logs until stable.
5. Keep the previous checkout/image available for rollback.

Migrations must be backward-compatible with the previous pool version during a
rolling upgrade; destructive migrations need a two-step deploy. The scaffold
builds images locally; for multi-host production, tag and push them to a
registry and pin digests per release instead of rebuilding on the host.

## 11. Shutdown

```bash
make down                  # stop and remove containers, keep volumes
docker compose --env-file .env down   # same
```

`docker compose down -v` also deletes Postgres, Redis, Caddy, and Grafana data.
Never run it on a host that has not been backed up.
