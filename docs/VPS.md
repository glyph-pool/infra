# VPS API deployment

Status: scaffold production path for the first auth slice. The web remains a
Cloudflare Worker; the VPS runs the Hono pool API, PostgreSQL, and Redis. The
native scorer and payout signer are not deployed yet.

## Host

- Ubuntu 24.04, root access, Docker Engine + Compose plugin.
- Deployment branch: `main`, after local and `dev` verification.
- No inbound public ports are required. `cloudflared` runs on the host and
  connects out to Cloudflare.

## Layout

```text
/opt/glyph-pool/
  infra/   # clone of glyph-pool/infra at main
  pool/    # clone of glyph-pool/pool at main
```

`infra/compose.vps.yaml` removes the pool's dependency on the unimplemented
scorer and starts only `postgres`, `redis`, and `pool`.

## Environment

Create `/opt/glyph-pool/infra/.env` with mode `0600`. Required values:

```dotenv
POSTGRES_PASSWORD=<random>
POSTGRES_USER=glyph
POSTGRES_DB=glyph_pool
BETTER_AUTH_SECRET=<48 random bytes, base64>
PUBLIC_API_BASE_URL=https://api.pool.glyphq.org
PUBLIC_WEB_URL=https://pool.glyphq.org
COOKIE_DOMAIN=.pool.glyphq.org
PROVIDER_BASE_URL=https://provider.example
PROVIDER_TOKEN=<provider partner token>
TURNSTILE_SECRET_KEY=<Turnstile secret>
GRAFANA_ADMIN_PASSWORD=<local only>
SCORER_URL=http://scorer:4100
```

`API_SITE_ADDRESS`/`POOL_SITE_ADDRESS` are unused by this overlay; no Caddy is
started. Do not commit `.env`.

## Start and migrate

```bash
cd /opt/glyph-pool/infra
docker compose -f compose.yaml -f compose.vps.yaml --env-file .env \
  up -d postgres redis
docker compose -f compose.yaml -f compose.vps.yaml --env-file .env \
  run --rm pool bun run db:migrate
docker compose -f compose.yaml -f compose.vps.yaml --env-file .env \
  up -d pool
curl -fsS http://127.0.0.1:4000/healthz
```

The pool publishes only `127.0.0.1:4000`.

## Cloudflare Tunnel

Create one remotely managed tunnel and set its ingress in the dashboard/API:

```text
api.pool.glyphq.org -> http://127.0.0.1:4000
```

Create the DNS CNAME `api.pool` to `<tunnel-id>.cfargotunnel.com` (proxied).
Run `cloudflared` as a systemd service with the tunnel token stored in a
root-owned `0600` environment file; never put the token in this repository.

Verify:

```bash
curl -fsS https://api.pool.glyphq.org/healthz
curl -fsS https://api.pool.glyphq.org/v1/public/status
```

## Web

The web Worker remains at `https://pool.glyphq.org` and uses
`PUBLIC_API_BASE_URL=https://api.pool.glyphq.org`. Deploy it from `main` after
the API health check passes. The API must allow the web origin through
`WEB_ORIGIN`; the current CORS/trusted-origin configuration uses that value.

## Out of scope

Scorer, share sessions, provider ingestion, ledger, payouts, and web-on-VPS.
Add them only after their repositories have real implementations and tests.
