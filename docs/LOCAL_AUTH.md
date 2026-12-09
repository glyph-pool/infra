# Local auth slice

End-to-end local walkthrough for the first slice: username + password sign-up,
sign-in, a web session cookie, a TUI bearer token, and authenticated surfaces.
It uses the compose data plane (Postgres 17, Redis 7) and runs the pool, web,
and TUI from their own checkouts under Bun. No provider, scorer, mining
WebSocket, ledger, or payout path is involved.

The pool owns its schema and migrations. This repository only provides the
database, cache, and the `make db-*` helpers.

## Prerequisites

- Bun 1.4.x (`bun --version`).
- Docker with Compose v2 and the `wsl` context active on this workstation
  (`docker context show`).
- Sibling checkouts next to `infra/`: `pool/`, `web/`, `miner/`.
- Ports `5432`, `6379`, `4000`, and `3000` free on loopback.

Start in the organization root that contains `infra/`, `pool/`, `web/`, and
`miner/`. The walkthrough moves between sibling checkouts; each `cd` below is
written to land in the named repository from the previous step.

## 1. Start Postgres and Redis

```bash
cd infra
cp .env.example .env          # first run only
$EDITOR .env                  # set POSTGRES_PASSWORD and BETTER_AUTH_SECRET
make db-up
make ps
```

`make db-up` is `docker compose --env-file .env up -d --wait postgres redis`;
`--wait` returns only after both healthchecks pass. Equivalent raw command:

```bash
docker compose --env-file .env up -d --wait postgres redis
```

Verify readiness explicitly:

```bash
docker compose --env-file .env exec -T postgres \
  pg_isready -U glyph -d glyph_pool
# /run/postgresql:5432 - accepting connections

docker compose --env-file .env exec -T redis redis-cli ping
# PONG
```

`make ps` should list both services as `(healthy)`. The compose healthchecks run
the same two probes, so a healthy status and these outputs mean the same thing.
Postgres and Redis are published on `127.0.0.1` only.

Some Docker-in-WSL installations cannot publish loopback ports through the
nftables bridge: `make ps` reports both services healthy, but a host process
cannot open `127.0.0.1:5432`. The compose model is still valid; only port
publishing is broken. Run the same images with host networking from `infra/`
for local verification:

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

These run on the host network, so `127.0.0.1:5432` and `127.0.0.1:6379` are
reachable directly with no port publishing; the pool, web, and `make
db-migrate` work unchanged. Verify them:

```bash
docker exec glyph-pool-pg-dev \
  pg_isready -U "${POSTGRES_USER:-glyph}" -d "${POSTGRES_DB:-glyph_pool}"
# /run/postgresql:5432 - accepting connections

docker exec glyph-pool-redis-dev redis-cli ping
# PONG
```

`make db-up` and `make db-down` manage the compose service containers and do
not control these host-network ones. While the workaround is active, use
`docker stop glyph-pool-pg-dev glyph-pool-redis-dev` and `docker start ...`
instead, and remove the volumes explicitly for a clean slate:

```bash
docker rm -f glyph-pool-pg-dev glyph-pool-redis-dev
docker volume rm glyph-pool-postgres-dev glyph-pool-redis-dev
```

The rest of this guide is identical either way; only the way the two ports are
reached changes.

## 2. Configure the pool

The pool reads `pool/.env`:

```bash
cd ../pool
cp .env.example .env          # first run only
```

Keep these values for the local slice (use the same password as `infra/.env`):

```dotenv
DATABASE_URL=postgres://glyph:glyph@127.0.0.1:5432/glyph_pool
BETTER_AUTH_URL=http://localhost:4000
WEB_ORIGIN=http://localhost:3000
COOKIE_DOMAIN=
PORT=4000
```

Generate the auth secret once and paste it into `pool/.env`:

```bash
openssl rand -base64 48
```

If you changed `POSTGRES_USER`, `POSTGRES_PASSWORD`, `POSTGRES_DB`, or
`POSTGRES_HOST_PORT` in `infra/.env`, update `DATABASE_URL` to match;
percent-encode URL-unsafe password characters. Do not commit `.env`; both
repositories ignore it.

## 3. Run migrations

In the pool checkout:

```bash
bun install --frozen-lockfile
bun run db:migrate
```

From `infra/`, the wrapper derives `DATABASE_URL` from `infra/.env` when it is
not already set:

```bash
cd ../infra
make db-migrate
cd ../pool
# equivalent: bun run --cwd ../pool db:migrate
```

`make db-migrate` only shells out to the pool's `db:migrate` script; this
repository does not own migrations and has no migration service. Re-running it
is safe and applies only pending migrations.

If the command reports that no migrations exist, the pool checkout has not
generated its drizzle migrations yet. That is a pool-repository state, not an
infra failure.

## 4. Start the pool

In the pool checkout:

```bash
bun run dev
```

The pool serves `http://localhost:4000` with better-auth mounted at
`/api/auth/*`. Check it in another shell:

```bash
curl -fsS http://localhost:4000/healthz
```

Startup validates its environment. Missing `DATABASE_URL` or
`BETTER_AUTH_SECRET` fails fast instead of serving; placeholder secrets are
rejected in production.

## 5. Start the web app

```bash
cd ../web
cp .env.example .env          # first run only
```

Set the local API base and keep the dev origin:

```dotenv
ORIGIN=http://localhost:3000
PORT=3000
PUBLIC_API_BASE_URL=http://localhost:4000
PUBLIC_TURNSTILE_SITE_KEY=
```

Then:

```bash
bun install --frozen-lockfile
bun run dev
```

Open <http://localhost:3000/register>. `PUBLIC_API_BASE_URL` is a SvelteKit
public environment value, read when the dev server starts; restart `bun run
dev` after changing it. Leave `PUBLIC_TURNSTILE_SITE_KEY` empty locally so the
widget is not rendered and the pool does not require a Turnstile secret.

## 6. Sign-up and sign-in over HTTP

These curls prove the API independently of the browser. Use a throwaway local
password; it stays in your shell history, so never use a real one.

Register a username (the email is synthetic and never delivered). Usernames are
3–24 characters of lowercase letters, digits, or `_`, and reserved names such
as `admin` or `pool` are rejected; passwords are 12–128 characters. Sign-up
also creates a session, so the response sets the cookie as well.

```bash
curl -i -c /tmp/glyph-pool.cookies \
  -H 'content-type: application/json' \
  -H 'origin: http://localhost:3000' \
  -d '{"email":"alice@id.glyph-pool.invalid","name":"alice","username":"alice","displayUsername":"alice","password":"<throwaway-password>"}' \
  http://localhost:4000/api/auth/sign-up/email
```

Sign in with username + password. The response sets the session cookie and, for
the TUI, the `set-auth-token` header:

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

Read it with the bearer token instead:

```bash
token=$(curl -sS -D - -o /dev/null \
  -H 'content-type: application/json' \
  -H 'origin: http://localhost:3000' \
  -d '{"username":"alice","password":"<throwaway-password>"}' \
  http://localhost:4000/api/auth/sign-in/username \
  | awk 'tolower($1) == "set-auth-token:" { print $2 }' | tr -d '\r')

test -n "$token" && \
  curl -fsS -H "Authorization: Bearer $token" \
    http://localhost:4000/api/auth/get-session
```

A wrong password must return an auth error, not a session. A duplicate username
must be rejected by sign-up.

## 7. Browser flow

1. Register at <http://localhost:3000/register>.
2. You are signed in and the dashboard renders the username.
3. Refresh: the session survives because the browser sends the cookie.
4. Sign out, then sign in at <http://localhost:3000/login>.
5. A signed-out visit to `/dashboard` redirects to `/login`.

If the dashboard bounces back to login, check the cookie notes below.

## 8. Localhost cookie behavior

- Local cookies are host-only because `COOKIE_DOMAIN` is empty. A `Domain`
  attribute cannot scope to `localhost`; setting `.glyphq.org` locally would
  make the browser drop the cookie.
- `SameSite=Lax` is sufficient even though web (`:3000`) and pool (`:4000`) are
  different origins. The "site" ignores the port, so both are the same
  `http://localhost` site and the cookie is sent on credentialed fetches.
- Cookies are `HttpOnly`; JavaScript cannot read the session. Cross-origin
  fetches from the web app must use `credentials: "include"`, and the pool must
  trust `WEB_ORIGIN=http://localhost:3000`.
- Cookies are not `Secure` on `http://localhost`. Do not copy production cookie
  settings here.
- Use `localhost` consistently. A cookie set for `localhost` is not sent to
  `127.0.0.1` and vice versa; mixing the two hostnames looks like a missing
  session. The same applies to the `Origin` header.
- Production instead uses a `.pool.glyphq.org` cookie domain, `Secure`, and
  trusted origin `https://pool.glyphq.org`; see
  [`SECURITY.md`](SECURITY.md) and [`CLOUDFLARE.md`](CLOUDFLARE.md).

## 9. TUI bearer login

The TUI talks to the pool's HTTP API, not to Postgres, and stores the bearer
token from `set-auth-token`.

```bash
cd ../miner
bun install --frozen-lockfile
GLYPH_POOL_API_URL=http://localhost:4000 bun run dev
```

Log in with the username and password you registered. The authenticated shell
shows the username, the API base, and `not connected` for mining and ANN; this
slice has no mining session. The token is stored through `Bun.secrets` when an
OS keyring is available, with a `0600` fallback at
`~/.config/glyph-pool/credentials`. The miner accepts no token on the command
line and no token in `.env` or its config file; sign in once per machine.

Sign out with `L` on the TUI settings page and confirm with Enter; that clears
the stored credential. Never put the password or token in `.env`, a config
file, or shell history.

## 10. Verify the compose model and tear down

Validate the compose environment without starting anything:

```bash
cd ../infra
docker compose --env-file .env.example config --quiet
make config
```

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
| Pool fails to start on env validation | `pool/.env` exists and `BETTER_AUTH_SECRET` is at least 32 random bytes |
| Migration connects to the wrong database | `DATABASE_URL` in `pool/.env`; `POSTGRES_*` and `POSTGRES_HOST_PORT` in `infra/.env` |
| Web gets CORS or 401 on session | `WEB_ORIGIN=http://localhost:3000` in `pool/.env`; `PUBLIC_API_BASE_URL=http://localhost:4000` in `web/.env`; same host spelling |
| Login works but dashboard redirects | Cookie host/domain; `COOKIE_DOMAIN` must be empty locally |
| TUI says unauthorized | Token from `set-auth-token`; `GLYPH_POOL_API_URL` points at `http://localhost:4000` |
