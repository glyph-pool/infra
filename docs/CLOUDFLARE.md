# Cloudflare architecture and configuration

Canonical production topology:

- **Web**: Cloudflare Worker `glyph-pool-web` at `https://pool.glyphq.org`.
  Built with the OpenNext Cloudflare adapter from the Next.js app; serves the
  front end and a same-origin `/api/*` proxy.
- **Pool API**: Bun/Hono service on the origin VPS at `127.0.0.1:4000`,
  reachable only through a Cloudflare Tunnel hostname
  `https://api.pool.glyphq.org`. This is the Worker's `API_ORIGIN`.
- **Data**: PostgreSQL and Redis on the VPS private network. Task artifacts are
  served from Postgres today; R2 is the target artifact store. Neither database
  is published, tunneled, or reachable from the internet.
- **Miner/TUI**: connect directly to `wss://api.pool.glyphq.org/gpp/v1`
  through the same Tunnel. The Worker does not proxy WebSocket traffic.
- **Scorer / payout signer / Grafana**: Grafana may use a private Access-protected hostname. The
  scorer and payout signer are not deployed, and the scorer has no application authentication; do
  not publish it through a public Tunnel.

```
browser / miner
      |
  Cloudflare edge  (TLS, WAF, rate limits, Turnstile, cache)
      |                         |
  web Worker ── /api/* proxy ── api.pool.glyphq.org
      |                              │ Cloudflare Tunnel (origin-only)
      |                              ▼
      |                         origin VPS:
      |                           pool :4000 (127.0.0.1)
      |                           PostgreSQL / Redis (private)
      |                           scorer :4100 (private; not deployed)
      |                           payout signer (not implemented)
      |                           Grafana :3001 (Access)
      └── R2 artifacts
```

There is no public origin for the web or the API. The VPS receives no inbound
ports; `cloudflared` dials out. The web has no Cloudflare Tunnel ingress rule.
Caddy exists only in the local Docker Compose developer stack (see
`docs/DEPLOY.md`); it is not deployed to the VPS and is not part of production.

A Worker + Durable Objects pool implementation does not exist in this
repository. Do not treat it as a deployment target or assume Hyperdrive or
Durable Object namespaces are provisioned.

## DNS

| Record | Type | Target | Proxy |
| --- | --- | --- | --- |
| `pool` | Worker custom domain | `glyph-pool-web` Worker | Proxied by Cloudflare |
| `api.pool` | CNAME | `<TUNNEL_UUID>.cfargotunnel.com` | Proxied |
| `grafana` | CNAME | `<TUNNEL_UUID>.cfargotunnel.com` | Proxied, Access |

`pool` is attached to the Worker as a custom domain; Wrangler manages the DNS
record. Do not also create a CNAME for `pool`. `api.pool` resolves to the
private Tunnel and must not expose a public origin port. There is no scorer hostname until the
scorer gains an authentication mechanism; do not publish its unauthenticated port.

## Workers

- `web`: Next.js built with `@opennextjs/cloudflare`. Deploy from `main` only.
- The Worker proxies `/api/*` to `API_ORIGIN=https://api.pool.glyphq.org`.
  Browser authentication therefore uses `https://pool.glyphq.org/api/*` and
  requires no cross-origin browser configuration for the pool.
- The pool API is not a Worker. It is the Bun/Hono service on the VPS behind
  the Tunnel; its deployment and rollback procedure is in `docs/VPS.md`.
- Build and bindings are described in `web/docs/CLOUDFLARE.md`.
- The Worker needs no provider, database, auth, or Turnstile secret. Secrets are
  set on the pool host. Never put `PROVIDER_API_TOKEN`, `BETTER_AUTH_SECRET`, or
  Turnstile secrets in the repository or in `wrangler.jsonc`.
- `API_ORIGIN` is a Worker variable, not a browser-visible URL. It contains no
  credentials.

## Tunnel (origin only)

The Tunnel exposes origin services; it does not publish the web.

### Remotely-managed tunnel (recommended)

1. Zero Trust → Networks → Tunnels → Create tunnel on the origin VPS.
2. Add origin hostnames:
   - `api.pool.glyphq.org` → `http://127.0.0.1:4000`
   - `grafana.pool.internal` → `http://127.0.0.1:3001` (Access required)
3. Protect the private Grafana hostname with Cloudflare Access. The API hostname stays reachable
   for miner/TUI clients and is protected by WAF and rate limits, not Access. The scorer has no
   application authentication, so do not add a scorer hostname to this Tunnel until the pool can
   authenticate its egress and the scorer enforces that credential.
4. Put the tunnel token in the VPS service environment, never in the repo.
5. Do not add `pool.glyphq.org` or a web origin to this tunnel; the web is a
   Worker.

### Local/staging tunnel

The Compose `tunnel` profile is for local and staging parity only. It tunnels
Caddy on the private compose network. It is not a production deployment path
and its ingress rules do not apply to the VPS. See `docs/DEPLOY.md` §6.

## TLS and HTTP policy

- Edge TLS terminates at Cloudflare for the Worker and for the Tunnel
  hostname. The Tunnel origin (`127.0.0.1:4000`) is plain HTTP on loopback.
  Keep Automatic SSL/TLS (recommended) or Full; use Full (strict) only where a
  valid origin certificate and HTTPS origin exist, which is not the canonical
  Tunnel setup.
- Enable Always Use HTTPS, HSTS (short max-age first), TLS 1.3, minimum TLS
  1.2.
- Disable HTML rewriting (Rocket Loader, email obfuscation) on `api`.
- Set a maximum upload size at the edge: 2 MB web, 4 MB API. Task artifacts are
  not inlined into jobs; miners fetch them from `GET /v1/tasks/:sha256` over
  HTTPS. The current runtime serves them from Postgres; R2 signed URLs are the
  target.

## WAF

Enable the Cloudflare Managed Ruleset and OWASP Core Ruleset. Deploy new rules
in log mode, review, then enforce.

Custom rules worth having from day one:

- Block non-`GET`/`HEAD`/`OPTIONS` requests to static asset paths.
- Challenge requests with malformed or missing `Content-Type` on mutating API
  routes.
- Block requests to admin-looking paths on the public hosts (`/admin`,
  `/grafana`, `/.env`, `/.git`).
- Allow only expected methods on `/api/auth/*` (`GET`, `POST`).
- Restrict `/metrics` and admin API paths to loopback/allowlisted sources; they
  are not public endpoints.

Never block WebSocket upgrade requests by method alone; the handshake is a
`GET`.

Rate-limit starting points (tune from observed traffic, then enforce):

| Scope | Suggested start |
| --- | --- |
| `POST /api/auth/*` per IP (web Worker and API hosts) | 20 requests/minute |
| Mutating API requests per IP | 120 requests/minute |
| Web form submissions per IP | 20 requests/minute |
| WebSocket upgrades per IP | 10 requests/minute |

Exclude `/ws` and `/gpp/v1` from generic API limits; the session is one
long-lived connection. Keep a separate connection-attempt limit. Provider
callbacks, if any are introduced later, should use an authenticated path
excluded from generic limits.

## Turnstile

Turnstile values are a site-key/secret pair from one widget. Both sides must be
updated together; a mismatched pair rejects every credential-changing form.

| Value | Where | Used by |
| --- | --- | --- |
| `TURNSTILE_SITE_KEY` | Web `NEXT_PUBLIC_TURNSTILE_SITE_KEY` build value | Browser widget |
| `TURNSTILE_SECRET_KEY` | VPS pool API environment | Server-side verification |

- Create one widget scoped to `pool.glyphq.org`.
- Verify server-side with the token plus the client IP; reject on network
  failure to the verification endpoint (fail closed). Never trust a client
  claim that verification happened.
- The registration flow sends the token as `x-captcha-response`; the pool
  verifies it. Sign-in remains username/password for TUI compatibility and is
  protected by edge rate limits.

## Cache rules

Evaluate in order:

1. **Bypass** — hostname `api.pool.glyphq.org`; paths `/api/*`, `/ws*`,
   `/auth/*`; requests with `Authorization`, `Cookie`, or `Upgrade`; any
   response with `Set-Cookie`; R2 signed URLs and artifact downloads.
2. **Cache static assets** — `pool.glyphq.org` paths `/_next/static/*`,
   `/fonts/*`, `/brand/*`, `/favicon*`; edge TTL long (fingerprinted names).
3. **Cache public stats** — explicit public JSON endpoints, edge TTL 60s,
   stale-while-revalidate; never generic HTML that embeds session state.

Do not enable "Cache Everything" for the Worker or API origin. Do not cache
WebSocket traffic. Cloudflare closes idle WebSocket connections; the protocol
heartbeat must keep sessions alive through the edge.

## R2

| Bucket | Purpose | Access | Lifecycle |
| --- | --- | --- | --- |
| `glyph-pool-releases` | Miner/scorer binaries, signatures, checksums | Private; optional custom domain `releases.glyphq.org` | Keep releases; versioning on |
| `glyph-pool-task-artifacts` | Target content-addressed ANN/task blobs; the current pool serves them from Postgres | Private; short-lived signed URLs when enabled | Expire unreferenced objects after an agreed window |
| `glyph-pool-backups` | Encrypted Postgres dumps | Private | Retention rules in `docs/BACKUP.md` |

- Public bucket access is off. Releases may use a custom domain with cache
  rules; task artifacts always use signed URLs with short expiry.
- Use separate R2 API tokens per workload (pool, backup job, release CI). The current pool runtime does not read R2 credentials yet; do not treat the task-artifact bucket as live until the artifact store is switched.
- Set CORS only on `glyph-pool-task-artifacts` if browsers must fetch directly;
  prefer server-side fetch in the pool.
- Enable object versioning/lifecycle where available, and log deletions.

See `docs/BACKUP.md` for dump format, encryption, and restore drills.

## Zero Trust access

- Grafana and any future admin UI are published through separate Tunnel
  hostnames protected by Cloudflare Access, restricted to operator emails or a
  service token. They are not on the public `pool`/`api` hosts and their
  compose ports bind to loopback by default.
- Create one Access service token per CI system; rotate on staff departure.
- Never tunnel Postgres, Redis, Prometheus, or the unauthenticated scorer.

## Health and readiness

- `GET /healthz` on the pool is liveness only: the process is running and its
  HTTP loop is serving. It does not check Postgres or Redis.
- `GET /readyz` checks Postgres, that the committed Drizzle journal is applied
  exactly, and Redis when configured. Compose and Docker healthchecks probe
  `/readyz`; a 503 means no new traffic should be routed.
- The pool fails closed at startup when Postgres is unreachable. See
  `pool/docs/API.md`.

## Troubleshooting

| Symptom | Check |
| --- | --- |
| `502`/`1033` on `api.pool` | origin `cloudflared` connected? pool healthy on `127.0.0.1:4000`? check `cloudflared` and pool logs on the VPS |
| `502` on `pool.glyphq.org/api/*` | `API_ORIGIN` set on the Worker, Tunnel healthy, pool healthy |
| `524` | pool request exceeded edge timeout; check pool latency and provider retries |
| `1015` | rate limit hit; inspect rule and client behaviour before raising |
| WebSocket closes repeatedly | heartbeat interval vs Cloudflare idle timeout; check pool logs |
| Turnstile always fails | widget hostname, site/secret pair, clock skew, verification egress |
| Stale stats | cache rule ordering; purge only the affected URL |
| Certificate error | Worker custom domain/Tunnel DNS state; ports 80/443 are not required on the origin in Tunnel mode |

## Scaffold resources already created

These exist in the Cloudflare account under the `glyphq.org` zone:

| Resource | Name | Notes |
| --- | --- | --- |
| Worker | `glyph-pool-web` | custom domain `pool.glyphq.org`, deployed from `main` |
| R2 bucket | `glyph-pool-releases` | private, release artifacts |
| R2 bucket | `glyph-pool-task-artifacts` | private, content-addressed task data |
| R2 bucket | `glyph-pool-backups` | private, encrypted database dumps |
| Queue | `glyph-pool-payouts` | signer intents; consumer not wired yet |
| Queue | `glyph-pool-provider-retries` | deferred provider retries; consumer not wired yet |

Not provisioned yet: the VPS Tunnel, Turnstile widget, and the private Grafana
hostname. The scorer and payout signer are not deployed. The pool is the VPS
service documented in `docs/VPS.md`.
Hyperdrive and Durable Objects are not part of the canonical topology.

The Next.js web Worker is built and deployed with the OpenNext adapter
(`bun run deploy:cloudflare` in `web/`, which runs `opennextjs-cloudflare build`
and then `deploy`). `bunx wrangler tail` and `wrangler` bindings management
remain valid. `cf` is used for auth, DNS, R2, queues, and account operations.
