# VPS API deployment

Status: live since 2026-12-10. The pool API `0.1.0` runs on this VPS behind a
Cloudflare Tunnel, and the scorer `0.1.0` runs privately without a tunnel; the
web is a Cloudflare Worker at `https://pool.glyphq.org`. PostgreSQL and Redis
stay private. The API is published only through `https://api.pool.glyphq.org`
backed by `127.0.0.1:4000`. There is no Caddy and no public HTTP port on this
host. The payout signer is not implemented.

Two deployment states are described below and must not be confused:

- **Live today**: the host builds the base compose stack locally, including the scorer. The pool
  and scorer images are therefore *not* digest-pinned, and the host needs the `pool/` and
  `scorer/` checkouts.
- **Target**: the API-only overlay plus the release overlay pins the pool and migrator by digest
  and never builds application code. The scorer is absent from that model because no scorer
  container image is published yet; it remains an explicit, documented exception until there is
  one.

## Host

- Ubuntu 24.04 on x86_64, root access, Docker Engine + Compose plugin.
- Deployment branch: `main`, after local and `dev` verification.
- No inbound public ports are required. `cloudflared` runs on the host and
  connects out to Cloudflare.
- Postgres and Redis stay on the private Docker network and loopback debug
  ports. Never publish or tunnel them.
- x86_64 matters: the pool image is published for `linux/amd64`, and the
  scorer's published builds and CI target Linux x64. Miner releases are Linux
  x64 / Windows x64 only. Do not provision an ARM VPS for this stack.

## Layout

```text
/opt/glyph-pool/
  infra/   # clone of glyph-pool/infra at main
  pool/    # clone of glyph-pool/pool at main (live local-build path)
  scorer/  # clone of glyph-pool/scorer at main (live local-build path)
```

The live host currently runs the local-build compose project with `pool`, `scorer`, `postgres` and
`redis`; `SCORER_URL` points at the private scorer service. Moving the pool to the pinned release
overlay (`compose.release.yaml`) remains the target deployment path. The scorer cannot move with
it until a scorer image is published and added to the release overlay.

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
PUBLIC_API_BASE_URL=https://api.pool.glyphq.org
# SCORER_URL=http://scorer:4100 (only when the optional scorer profile runs)
# METRICS_TOKEN= (optional; enables the private /metrics scrape)
```

Do not copy `.env.example` to the VPS: it carries localhost origins,
`NODE_ENV=development`, and an empty Turnstile pair. Use the production values
above.

- Compose maps `PUBLIC_WEB_URL` to both the pool's `WEB_ORIGIN` and
  `BETTER_AUTH_URL`. Browser auth is same-origin through the Worker's `/api/*`
  proxy, so the public auth URL is the web origin, not the API hostname.
- `PUBLIC_API_BASE_URL` must be an HTTPS origin with no path, query, or
  fragment, and must not be the provider host. Set it explicitly as above; an
  empty value falls back to `API_ORIGIN`, but a copied `http://localhost:4000`
  makes the pool refuse to start in production.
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
- `SCORER_URL` is empty in the default API-only model. Set it to
  `http://scorer:4100` only when starting the optional `scorer` profile; the
  pool then gates job issuance on the scorer's `/readyz`.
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

The pool publishes only `127.0.0.1:4000`. The API-only overlay profiles off
`web`, `caddy`, and `scorer`, so these commands cannot start or build them by
accident.

Before copying files to the host, run `make validate` in a local checkout. It
renders every compose model and checks the release file when `.env.release`
exists; it never contacts this host.

### Optional scorer profile (current live-host exception)

No scorer container image is published, so the scorer cannot be digest-pinned
yet. The live host runs it from a local build. If you must do the same on a new
host, pin the source commit explicitly and keep the previous image for rollback:

```bash
git -C /opt/glyph-pool/scorer fetch --tags
git -C /opt/glyph-pool/scorer checkout <scorer-vX.Y.Z>
scorer_sha="$(git -C /opt/glyph-pool/scorer rev-parse --short=12 HEAD)"
echo "$scorer_sha"                          # record this in the release notes

cd /opt/glyph-pool/infra
# On an existing host, keep the running image before rebuilding it.
docker tag glyph-pool-scorer:latest glyph-pool-scorer:rollback-<previous-sha>
SCORER_GIT_SHA="$scorer_sha" \
  docker compose -f compose.yaml -f compose.vps.yaml --env-file .env \
    --profile scorer build scorer
docker compose -f compose.yaml -f compose.vps.yaml --env-file .env \
  --profile scorer up -d --no-build scorer
```

Set `SCORER_URL=http://scorer:4100` in `.env` before starting or recreating the
pool; an already-running pool with an empty `SCORER_URL` reports
`scorer_not_configured` until it is recreated. The scorer stays on the private
`backend` network with only a loopback debug port, has no application
authentication, and must never be tunneled.

Closing the gap requires a published scorer image (built from the scorer
repository) added to `compose.release.yaml` with a digest, the same way the pool
is pinned. Until that exists, treat the scorer as a documented unpinned
exception rather than silently rebuilding it during a pool release.

## Health and readiness

```bash
# Liveness: process and HTTP loop
curl -fsS http://127.0.0.1:4000/healthz

# Readiness: Postgres, committed migration journal, Redis when configured
curl -fsS http://127.0.0.1:4000/readyz

# Public status through the API itself
curl -fsS http://127.0.0.1:4000/v1/public/status

# Scorer, when the optional profile is running
curl -fsS http://127.0.0.1:4100/healthz
curl -fsS http://127.0.0.1:4100/readyz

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
- `/readyz` does **not** depend on the scorer. When the scorer profile is not
  running, or `SCORER_URL` is empty, `/v1/public/status` reports `mining.mode:
  "degraded"` with `scorer_not_configured`; that is the expected state, not a
  failed rollout. No job is issued until the scorer's `/readyz` answers ready.
- The scorer's Docker healthcheck probes `/healthz` (liveness); its `/readyz`
  is the signal the pool gates work on. Query both after a restart: the
  container can be healthy while the engine is still initializing.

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
8. The scorer is not part of the pinned release. Do not rebuild it as part of a
   pool upgrade; leave the running scorer image untouched. If a scorer change
   is separately required, record its source commit, tag the previous image,
   and rebuild with `--profile scorer` as shown above.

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
6. If a scorer rebuild accompanied the failed release, point the
   `glyph-pool-scorer:latest` tag back at the recorded
   `glyph-pool-scorer:rollback-<sha>` image and recreate it:
   `docker compose ... --profile scorer up -d --no-build scorer`. The database
   restore and scorer rollback are independent decisions; record both.

## Cloudflare Tunnel

Production uses one remotely managed Tunnel (`glyph-pool-vps`) with this
desired ingress:

```text
api.pool.glyphq.org -> http://127.0.0.1:4000
```

The canonical remote body is
[`../cloudflare/tunnel.remote.json.example`](../cloudflare/tunnel.remote.json.example);
the locally-managed equivalent is
[`../cloudflare/tunnel.yml.example`](../cloudflare/tunnel.yml.example). API
origin settings: `connectTimeout 5s`, `tcpKeepAlive 30s`,
`keepAliveTimeout 90s`, `httpHostHeader api.pool.glyphq.org`,
`http2Origin false`. The remote API body takes integer seconds (`5`, `30`,
`90`), not YAML durations.

The live Tunnel currently has the same hostnames with cloudflared defaults (no
`originRequest` overrides). Adopting the body is optional and low-risk; inspect
and validate before changing anything:

```bash
cf tunnels config get <TUNNEL_ID>
cf tunnels config update <TUNNEL_ID> --dry-run \
  --body "$(cat infra/cloudflare/tunnel.remote.json.example)"
# The real update is a deliberate operator action:
# cf tunnels config update <TUNNEL_ID> \
#   --body "$(cat infra/cloudflare/tunnel.remote.json.example)"
```

The proxied DNS CNAME `api.pool` → `<tunnel-id>.cfargotunnel.com` already
exists; verify it through the API rather than recreating it:
`cf dns records list --zone glyphq.org -q`. Run `cloudflared` as a systemd
service with the tunnel token stored in a root-owned `0600` environment file;
never put the token in this repository. `cloudflared` reads `TUNNEL_TOKEN` from
the environment, so the token is not in `ExecStart` or `ps` output. A minimal
unit:

```ini
# /etc/systemd/system/cloudflared-glyph-pool.service
[Unit]
Description=Cloudflare Tunnel for the Glyph Pool API
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=/etc/cloudflared/glyph-pool.env
ExecStart=/usr/bin/cloudflared tunnel --no-autoupdate --protocol auto --metrics 127.0.0.1:20241 run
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
systemctl status cloudflared-glyph-pool
journalctl -u cloudflared-glyph-pool -n 100 --no-pager
```

For a locally-managed tunnel, use `cloudflare/tunnel.yml.example`. Do not add a
`pool.glyphq.org` or scorer rule; the web is a Worker and the scorer has no
application authentication. Do not add Cloudflare Access to `api.pool`; GPP/1
authenticates inside the WebSocket handshake.

Verify the HTTP and WebSocket paths:

```bash
curl -fsS https://api.pool.glyphq.org/healthz
curl -fsS https://api.pool.glyphq.org/v1/public/status
curl -fsS https://pool.glyphq.org/api/auth/get-session   # Worker same-origin proxy

# Expect HTTP/1.1 101; curl then times out because the socket stays open.
curl -sS -D - -o /dev/null --http1.1 --max-time 3 \
  -H 'Connection: Upgrade' -H 'Upgrade: websocket' \
  -H 'Sec-WebSocket-Version: 13' \
  -H 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==' \
  https://api.pool.glyphq.org/gpp/v1 2>/dev/null | awk 'NR==1 {print $2}'

# A plain GET must be rejected, and an HTTP/2 upgrade attempt also returns 426.
curl -sS -o /dev/null -w '%{http_code}\n' https://api.pool.glyphq.org/gpp/v1
```

If the public path fails while `http://127.0.0.1:4000/readyz` is 200, follow
the fallback order in
[`CLOUDFLARE.md` § Fallback plan](CLOUDFLARE.md#fallback-plan). Do not remove
the Tunnel, ingress, or DNS as a first response: there is no public origin port.

## Web

The web Worker is built and deployed separately from `web/` with the OpenNext
adapter (`bun run deploy:cloudflare`) and attached to the custom domain
`https://pool.glyphq.org`. It calls this API through
`API_ORIGIN=https://api.pool.glyphq.org`; the browser uses same-origin
`/api/*` and never sees the API hostname. The Worker maps `/api/auth/*`
unchanged and `/api/v1/*` to `/v1/*`. Deploy the Worker from `main` after the
API checks pass. The pool allows the web origin through `WEB_ORIGIN`.

## Out of scope

A digest-pinned scorer image (blocked on publishing one from the scorer
repository), web-on-VPS, and Caddy. The pool already implements share sessions,
provider ingestion, ledger, and payouts; the payout signer remains unimplemented
and must not be given placeholder credentials.
