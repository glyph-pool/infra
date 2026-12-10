# VPS API deployment

Status: canonical production target for the pool API; nothing here is deployed yet. The web is a
Cloudflare Worker at `https://pool.glyphq.org`; the VPS is intended to run the Hono pool API,
PostgreSQL and Redis. The API is published only through a Cloudflare Tunnel
hostname `https://api.pool.glyphq.org` backed by `127.0.0.1:4000`. There is no
Caddy and no public HTTP port on this host. The native scorer is implemented
but not deployed here; the payout signer is not implemented.

## Host

- Ubuntu 24.04, root access, Docker Engine + Compose plugin.
- Deployment branch: `main`, after local and `dev` verification.
- No inbound public ports are required. `cloudflared` runs on the host and
  connects out to Cloudflare.
- Postgres and Redis stay on the private Docker network and loopback debug
  ports. Never publish or tunnel them.

## Layout

```text
/opt/glyph-pool/
  infra/   # clone of glyph-pool/infra at main
  pool/    # clone of glyph-pool/pool at main
```

`infra/compose.vps.yaml` removes the pool's dependency on the scorer and starts only `postgres`,
`redis`, and `pool`. The scorer is implemented in its repository but is not deployed on this host
yet; set `SCORER_URL` when a private scorer is provisioned.

## Environment

Create `/opt/glyph-pool/infra/.env` with mode `0600`. Required values:

```dotenv
NODE_ENV=production
POSTGRES_PASSWORD=<random>
POSTGRES_USER=glyph
POSTGRES_DB=glyph_pool
BETTER_AUTH_SECRET=<48 random bytes, base64>
PUBLIC_WEB_URL=https://pool.glyphq.org
API_ORIGIN=https://api.pool.glyphq.org
COOKIE_DOMAIN=
ADMIN_USER_IDS=
PROVIDER_BASE_URL=<provider API base URL>
PROVIDER_TOKEN=<provider partner token>
TURNSTILE_SECRET_KEY=<Turnstile secret>
TURNSTILE_SITE_KEY=<Turnstile site key>
TURNSTILE_OPT_OUT=false
# SCORER_URL= (set only when the private scorer is deployed)
# PUBLIC_API_BASE_URL= (optional; defaults to API_ORIGIN)
# METRICS_TOKEN= (optional; enables the private /metrics scrape)
```

- Compose maps `PUBLIC_WEB_URL` to both the pool's `WEB_ORIGIN` and
  `BETTER_AUTH_URL`. Browser auth is same-origin through the Worker's `/api/*`
  proxy, so the public auth URL is the web origin, not the API hostname.
- Keep `COOKIE_DOMAIN` empty: the browser never calls the API hostname and the
  session cookie stays host-only. If an operator deliberately shares sessions
  with the API host, the pool accepts only the exact `.pool.glyphq.org` value.
  Never set `.glyphq.org`.
- `API_ORIGIN` is the Worker's server-only proxy upstream. It is also the
  fallback for the pool's `PUBLIC_API_BASE_URL` (task-artifact origin) when that
  variable is empty; it is never exposed to the browser as a config value.
- `ADMIN_USER_IDS` is a comma-separated list of immutable better-auth user IDs.
  Never use usernames; a signup or rename cannot claim admin.
- `TURNSTILE_SITE_KEY` and `TURNSTILE_SECRET_KEY` must be a coherent pair from
  one widget. Production rejects a partial pair unless
  `TURNSTILE_OPT_OUT=true` is the documented opt-out.
- `API_SITE_ADDRESS`/`POOL_SITE_ADDRESS` are not used by this overlay; no Caddy
  is started and no web is built here.

Do not commit `.env`.

## Start and migrate

The pool image and the migrator image are pinned by digest per release through
the committed `compose.release.yaml`, which clears each service's `build` so the
host never builds application code. The release environment supplies the two
digest variables:

```dotenv
POOL_IMAGE=registry.example/glyph-pool/pool@sha256:<digest>
POOL_MIGRATOR_IMAGE=registry.example/glyph-pool/pool-migrator@sha256:<digest>
```

First deploy and every upgrade run migrations before the new API starts:

```bash
cd /opt/glyph-pool/infra
docker compose -f compose.yaml -f compose.vps.yaml -f compose.release.yaml \
  --env-file .env --env-file .env.release pull pool migrator
docker compose -f compose.yaml -f compose.vps.yaml -f compose.release.yaml \
  --env-file .env --env-file .env.release up -d postgres redis
docker compose -f compose.yaml -f compose.vps.yaml -f compose.release.yaml \
  --env-file .env --env-file .env.release run --rm migrator
docker compose -f compose.yaml -f compose.vps.yaml -f compose.release.yaml \
  --env-file .env --env-file .env.release up -d --no-build pool
```

The pool publishes only `127.0.0.1:4000`.

## Health and readiness

```bash
# Liveness: process and HTTP loop
curl -fsS http://127.0.0.1:4000/healthz

# Readiness: Postgres, committed migration journal, Redis when configured
curl -fsS http://127.0.0.1:4000/readyz

# Public status through the API itself
curl -fsS http://127.0.0.1:4000/v1/public/status

docker compose -f compose.yaml -f compose.vps.yaml --env-file .env \
  exec -T postgres sh -c 'pg_isready -U "$POSTGRES_USER" -d "$POSTGRES_DB"'
docker compose -f compose.yaml -f compose.vps.yaml --env-file .env \
  exec -T redis redis-cli ping
```

- `/healthz` is **liveness only**: it returns 200 while the Bun process and its
  HTTP loop are running. It does not check Postgres or Redis.
- `/readyz` is implemented and checks Postgres, that the committed Drizzle
  journal is applied exactly, and Redis when `REDIS_URL` is configured. A 503
  means the API must not receive new traffic. Compose and Docker healthchecks
  probe `/readyz`.
- The process fails closed at startup when Postgres is unreachable.
- Gate rollout on: migrator exited 0, `/readyz` 200, Postgres `pg_isready`
  accepting, Redis `PONG`, `/v1/public/status` 200, successful sign-in on a
  canary, and clean pool logs.
- `/readyz` does **not** depend on the scorer. Until a scorer is deployed and
  `SCORER_URL` points at it, `/v1/public/status` reports `mining.mode:
  "degraded"` with `scorer_not_configured`; that is the expected state, not a
  failed rollout. No job is issued until the scorer's `/readyz` answers ready.

Upgrade only after the checks above pass on the new image. If they fail, use the
rollback procedure below.

## Upgrade and rollback

Keep each release's pinned digests in a dated environment file, for example
`/opt/glyph-pool/releases/2026-12-09.env`. `.env.release` holds the current
`POOL_IMAGE` and `POOL_MIGRATOR_IMAGE`; the dated copy is the rollback target.
Do not overwrite a dated file during an upgrade.

### Upgrade

1. Take a fresh encrypted backup of Postgres and copy it off-host per
   `docs/BACKUP.md`. Copy the current `.env.release` to a dated file under
   `/opt/glyph-pool/releases/` before changing anything.
2. Review the migrations in the new pool release. Migrations are forward-only;
   destructive or non-backward-compatible changes require an expand/contract
   release before the API change.
3. Write the new digests into `.env.release` with the new `POOL_IMAGE` and
   `POOL_MIGRATOR_IMAGE` values (never `latest`).
4. Pull both pinned images and confirm the digests match the release file.
5. Run the new migrator once and require exit status 0.
6. Recreate the API with `up -d --no-build pool`.
7. Verify health and readiness checks above, then the public path through the
   Tunnel: `https://api.pool.glyphq.org/healthz`,
   `https://api.pool.glyphq.org/v1/public/status`, and
   `https://pool.glyphq.org/api/auth/get-session`.

```bash
# Upgrade to the new release file
docker compose -f compose.yaml -f compose.vps.yaml -f compose.release.yaml \
  --env-file .env --env-file .env.release pull pool migrator
docker compose -f compose.yaml -f compose.vps.yaml -f compose.release.yaml \
  --env-file .env --env-file .env.release run --rm migrator
docker compose -f compose.yaml -f compose.vps.yaml -f compose.release.yaml \
  --env-file .env --env-file .env.release up -d --no-build pool
```

### Rollback

1. Stop the API before changing images:
   `docker compose ... --env-file .env --env-file .env.release stop pool`.
2. If the failed release applied a schema change that the previous image cannot
   read or write, restore the pre-upgrade backup before starting the previous
   image. Do not run an old image against an incompatible schema; migrations
   are not automatically reversible.
3. Start the previous release file's digest:

   ```bash
   docker compose -f compose.yaml -f compose.vps.yaml -f compose.release.yaml \
     --env-file .env --env-file /opt/glyph-pool/releases/<previous>.env up -d --no-build pool
   ```

4. Re-run the health and readiness checks (migrator state is unchanged unless
   the backup was restored; then rerun the previous migrator).
5. Verify the Tunnel path and a canary sign-in. Record the rollback reason,
   digest, and whether the database was restored.

## Cloudflare Tunnel

Create one remotely managed tunnel and set its ingress in the dashboard/API:

```text
api.pool.glyphq.org -> http://127.0.0.1:4000
```

Create the DNS CNAME `api.pool` to `<tunnel-id>.cfargotunnel.com` (proxied).
Run `cloudflared` as a systemd service with the tunnel token stored in a
root-owned `0600` environment file; never put the token in this repository. A
minimal unit:

```ini
# /etc/systemd/system/cloudflared-glyph-pool.service
[Unit]
Description=Cloudflare Tunnel for the Glyph Pool API
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=/etc/cloudflared/glyph-pool.env
ExecStart=/usr/bin/cloudflared tunnel --no-autoupdate --metrics 127.0.0.1:20241 run --token ${TUNNEL_TOKEN}
Restart=on-failure
RestartSec=5s

[Install]
WantedBy=multi-user.target
```

```bash
install -d -m 700 /etc/cloudflared
install -m 600 /dev/null /etc/cloudflared/glyph-pool.env
$EDITOR /etc/cloudflared/glyph-pool.env   # TUNNEL_TOKEN=<token>; no shell history
systemctl daemon-reload
systemctl enable --now cloudflared-glyph-pool
```

For a locally-managed tunnel, use `cloudflare/tunnel.yml.example`. Do not add a
`pool.glyphq.org` or scorer rule; the web is a Worker and the scorer has no
application authentication.

Verify:

```bash
curl -fsS https://api.pool.glyphq.org/healthz
curl -fsS https://api.pool.glyphq.org/v1/public/status
curl -fsS https://pool.glyphq.org/api/auth/get-session   # Worker same-origin proxy
```

## Web

The web Worker is built and deployed separately from `web/` with the OpenNext
adapter (`bun run deploy:cloudflare`) and attached to the custom domain
`https://pool.glyphq.org`. It calls this API through
`API_ORIGIN=https://api.pool.glyphq.org`; the browser uses same-origin
`/api/*` and never sees the API hostname. The Worker maps `/api/auth/*`
unchanged and `/api/v1/*` to `/v1/*`. Deploy the Worker from `main` after the
API checks pass. The pool allows the web origin through `WEB_ORIGIN`.

## Out of scope

Scorer deployment, share sessions, provider ingestion, ledger, payouts, and
web-on-VPS. Add them only after their repositories have real implementations and
tests. Caddy is not part of this deployment.
