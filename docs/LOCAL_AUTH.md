# Local auth slice

End-to-end local walkthrough for the browser auth slice: username + password
sign-up, sign-in, a same-origin session cookie, and authenticated surfaces. It
uses the compose data plane (Postgres 17, Redis 7) and runs the pool and web
from their own checkouts under Bun. No provider, scorer, mining WebSocket,
ledger, payout, or TUI path is involved.

The pool owns its schema and migrations. This repository only provides the
database, cache, and the `make db-*` helpers.

## Prerequisites

- Bun 1.4.x (`bun --version`).
- Docker with Compose v2.
- Sibling checkouts next to `infra/`: `pool/` and `web/`.
- Ports `5432`, `6379`, `4000`, and `3000` free on loopback.

## 1. Start Postgres and Redis

```bash
cd infra
cp .env.example .env          # first run only
$EDITOR .env                  # set POSTGRES_PASSWORD and BETTER_AUTH_SECRET
make db-up
make ps
```

`make db-up` is `docker compose --env-file .env up -d --wait postgres redis`;
`--wait` returns only after both healthchecks pass. Verify:

```bash
docker compose --env-file .env exec -T postgres \
  pg_isready -U glyph -d glyph_pool
docker compose --env-file .env exec -T redis redis-cli ping
# PONG
```

Some Docker-in-WSL installations cannot publish loopback ports through the
nftables bridge. If the services are healthy but a host process cannot reach
`127.0.0.1:5432`, run the same images with host networking:

```bash
set -a; . ./.env; set +a

docker run -d --name glyph-pool-pg-dev --network host \
  -e POSTGRES_USER="${POSTGRES_USER:-glyph}" \
  -e POSTGRES_PASSWORD="${POSTGRES_PASSWORD:?set POSTGRES_PASSWORD in .env}" \
  -e POSTGRES_DB="${POSTGRES_DB:-glyph_pool}" \
  -v glyph-pool-postgres-dev:/var/lib/postgresql/data \
  postgres:17-alpine

docker run -d --name glyph-pool-redis-dev --network host \
  -v glyph-pool-redis-dev:/data \
  redis:7-alpine \
  redis-server --appendonly yes --appendfsync everysec
```

Remove them with `docker rm -f glyph-pool-pg-dev glyph-pool-redis-dev` and
delete the volumes for a clean slate.

## 2. Configure the pool

```bash
cd ../pool
cp .env.example .env          # first run only
```

Use these values for the local slice (match the password in `infra/.env`):

```dotenv
DATABASE_URL=postgres://glyph:glyph@127.0.0.1:5432/glyph_pool
REDIS_URL=redis://127.0.0.1:6379/0
BETTER_AUTH_URL=http://localhost:3000
WEB_ORIGIN=http://localhost:3000
COOKIE_DOMAIN=
PORT=4000
```

Generate the auth secret once and paste it into `pool/.env`:

```bash
openssl rand -base64 48
```

`BETTER_AUTH_URL` is the web origin because browser auth is same-origin through
the web `/api/*` proxy. Leave `TURNSTILE_SECRET_KEY`, `TURNSTILE_SITE_KEY`, and
`ADMIN_USER_IDS` empty locally. Do not commit `.env`.

## 3. Run migrations

```bash
bun install --frozen-lockfile
bun run db:migrate
```

From `infra/`, `make db-migrate` derives `DATABASE_URL` from `infra/.env` when
it is not already set. Re-running migrations is safe. The pool's `/readyz`
fails while the committed migration journal is not applied exactly.

## 4. Start the pool

```bash
bun run dev
```

Check liveness and readiness:

```bash
curl -fsS http://localhost:4000/healthz
curl -fsS http://localhost:4000/readyz
```

Startup validates its environment and fails closed if Postgres is unreachable.
Empty or placeholder auth secrets are rejected in production; local development
does not require Turnstile or admin IDs.

## 5. Start the web app

```bash
cd ../web
cp .env.example .env          # first run only
```

Set the local server-only API origin and keep the dev origin:

```dotenv
ORIGIN=http://localhost:3000
PORT=3000
API_ORIGIN=http://localhost:4000
PUBLIC_TURNSTILE_SITE_KEY=
```

Then:

```bash
bun install --frozen-lockfile
bun run dev
```

Open <http://localhost:3000/register>. The browser calls same-origin `/api/*`;
the SvelteKit route proxies `/api/auth/*` unchanged and `/api/v1/*` to the
pool's `/v1/*`. Leave `PUBLIC_TURNSTILE_SITE_KEY` empty so the widget is not
rendered and the pool does not require Turnstile.

## 6. Sign-up and sign-in over HTTP

These curls prove the API independently of the browser. Use a throwaway local
password; it stays in your shell history, so never use a real one.

Register directly against the pool (the proxy path behaves the same). The email
is synthetic and never delivered; a supplied email is ignored. Usernames are
3–24 characters of lowercase letters, digits, or `_`; reserved names such as
`admin` or `pool` are rejected; passwords are 12–128 characters. Sign-up also
creates a session, so the response sets the cookie.

```bash
curl -i -c /tmp/glyph-pool.cookies \
  -H 'content-type: application/json' \
  -H 'origin: http://localhost:3000' \
  -d '{"email":"ignored@example.com","name":"alice","username":"alice","displayUsername":"alice","password":"<throwaway-password>"}' \
  http://localhost:4000/api/auth/sign-up/email
```

Sign in with username + password:

```bash
curl -i -c /tmp/glyph-pool.cookies \
  -H 'content-type: application/json' \
  -H 'origin: http://localhost:3000' \
  -d '{"username":"alice","password":"<throwaway-password>"}' \
  http://localhost:4000/api/auth/sign-in/username
```

Read the session with the cookie:

```bash
curl -fsS -b /tmp/glyph-pool.cookies \
  http://localhost:4000/api/auth/get-session
```

There is no bearer token. A wrong password must return an auth error, not a
session. A duplicate username must be rejected by sign-up, and a username
update must return `USERNAME_IS_IMMUTABLE`.

## 7. Browser flow

1. Register at <http://localhost:3000/register>.
2. You are signed in and the dashboard renders the username.
3. Refresh: the session survives because the browser sends the host-only cookie
   to the web origin and the proxy forwards it to the pool.
4. Sign out, then sign in at <http://localhost:3000/login>.
5. A signed-out visit to `/dashboard` redirects to `/login`.
6. `http://localhost:3000/api/v1/public/status` works through the proxy.

If the dashboard bounces back to login, check that `API_ORIGIN` points at the
pool and that you used the same hostname spelling throughout.

## 8. Localhost cookie behavior

- Local cookies are host-only because `COOKIE_DOMAIN` is empty. A `Domain`
  attribute cannot scope to `localhost`; setting `.pool.glyphq.org` locally
  would make the browser drop the cookie.
- The browser only talks to `http://localhost:3000`, so no cross-origin cookie
  or CORS configuration is involved. Server loads call `API_ORIGIN` directly.
- Cookies are `HttpOnly`; JavaScript cannot read the session.
- Cookies are not `Secure` on `http://localhost`. Do not copy production cookie
  settings here.
- Use `localhost` consistently. A cookie set for `localhost` is not sent to
  `127.0.0.1` and vice versa.
- Production keeps the cookie host-only, `Secure`, and same-origin through the
  Worker proxy; see [`SECURITY.md`](SECURITY.md) and
  [`CLOUDFLARE.md`](CLOUDFLARE.md).

## 9. Rate limits and admin bootstrap locally

- Auth rate limiting is enabled only in production (`NODE_ENV=production`).
  Local development does not need Redis-backed enforcement to sign in.
- To exercise it locally, run the pool with `NODE_ENV=production`, HTTPS
  origins, `REDIS_URL`, and `TURNSTILE_OPT_OUT=true`. Production config requires
  a coherent Turnstile pair unless opted out.
- Admin bootstrap is by immutable user ID. After creating an account, copy its
  `user.id` from Postgres into `ADMIN_USER_IDS` and restart the pool. Never use a
  username; usernames cannot claim the role.

## 10. Verify the compose model and tear down

```bash
cd ../infra
docker compose --env-file .env.example config --quiet
make config
```

`make config` fills CI-only values for required empty secrets; it validates the
model without starting anything.

Stop the data plane, keeping named volumes:

```bash
make db-down
```

Stop the whole stack (still keeping volumes):

```bash
docker compose --env-file .env down
```

`docker compose --env-file .env down -v` deletes the Postgres and Redis volumes
and all local users/sessions. Use it only when you intend a clean slate.

## Troubleshooting

| Symptom | Check |
| --- | --- |
| `make db-up` exits before healthy | `docker compose --env-file .env ps`, then `logs postgres` / `logs redis` |
| Pool fails to start on env validation | `pool/.env` exists and `BETTER_AUTH_SECRET` is at least 32 non-placeholder bytes |
| `/readyz` returns 503 | `DATABASE_URL`, applied migrations, and `REDIS_URL` when configured |
| Migration connects to the wrong database | `DATABASE_URL` in `pool/.env`; `POSTGRES_*` and `POSTGRES_HOST_PORT` in `infra/.env` |
| Web gets 502 on `/api/*` | `API_ORIGIN=http://localhost:4000` in `web/.env`; pool healthy |
| Login works but dashboard redirects | Cookie host/domain; `COOKIE_DOMAIN` must be empty locally |
| Sign-up is rejected | Username policy, duplicate name, banned name, or production Turnstile pair |
