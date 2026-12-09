# Cloudflare architecture and configuration

Production is hybrid today: the web app is a Cloudflare Worker; the Hono pool API
is the Bun service on the origin VPS behind a private Tunnel; PostgreSQL and
Redis live on that VPS; artifacts live in R2. The Worker + Durable Objects pool
layout is the migration target. Cloudflare Tunnel currently exposes only the
private API, scorer, payout signer, and operator dashboards.

```
browser / miner
      |
  Cloudflare edge  (TLS, WAF, rate limits, Turnstile, cache)
      |                         |
  web Worker  ── /api/* proxy ── private Tunnel ── origin VPS:
      |                                              pool :4000
      |                                              PostgreSQL / Redis
      |                                              scorer :4100 (not yet)
      |                                              payout signer (not yet)
      |                                              Grafana (Access)
      └── R2 artifacts
```

There is no public origin for web or the API. The VPS receives no inbound ports;
`cloudflared` dials out. Local Docker Compose remains the parity environment and
is documented in `docs/DEPLOY.md`; the VPS runbook is `docs/VPS.md`.

## DNS

| Record | Type | Target | Proxy |
| --- | --- | --- | --- |
| `pool` | Worker custom domain | `glyph-pool-web` Worker | Proxied |
| `api.pool` | CNAME | `<TUNNEL_UUID>.cfargotunnel.com` | Proxied |
| `scorer-origin` | CNAME | `<TUNNEL_UUID>.cfargotunnel.com` | Proxied |
| `grafana` | CNAME | `<TUNNEL_UUID>.cfargotunnel.com` | Proxied, Access |

`pool` is the Worker custom domain. `api.pool` resolves to the private Tunnel and
must not expose a public origin port. The scorer hostname stays private behind
Cloudflare Access plus a service token.

## Workers

- `web`: SvelteKit adapter-cloudflare. Deploy from `main` only.
- `pool`: currently Bun/Hono on the VPS behind the Tunnel; the Hono Worker plus
  `MiningSession` and `ProviderFeed` Durable Objects is the target. Deploy from
  `main` only, after `dev` verification.
- Build and bindings are described in `web/docs/CLOUDFLARE.md` and
  `pool/docs/CLOUDFLARE.md`.
- Secrets are set with `wrangler secret put` per environment. Never put
  `PROVIDER_API_TOKEN`, `BETTER_AUTH_SECRET`, or Turnstile secrets in the
  repository or in `wrangler.jsonc`.
- Hyperdrive connects the pool Worker to PostgreSQL. Keep transactions short and
  never hold one across a provider call.
- Durable Objects own per-session and per-tenant state. No Worker global holds a
  miner session or provider cursor.

## Tunnel (origin only)

### Remotely-managed tunnel (recommended)

1. Zero Trust → Networks → Tunnels → Create tunnel on the origin VPS.
2. Add private hostnames:
   - `api.pool.glyphq.org` → `http://127.0.0.1:4000`
   - `scorer-origin.pool.internal` → `http://127.0.0.1:4100`
   - `grafana.pool.internal` → `http://127.0.0.1:3001`
3. Protect both with Cloudflare Access. The pool Worker authenticates to the
   scorer with a service token plus its own `SCORER_SHARED_SECRET`.
4. Put the tunnel token in the VPS service environment, never in the repo.
5. Do not route `pool.glyphq.org` through this tunnel; it is the web Worker.

### Local/staging tunnel

The Compose `tunnel` profile is for local and staging parity only. It tunnels
Caddy on the private edge network, not production. See `docs/DEPLOY.md` §6.

## TLS and HTTP policy

- Edge TLS terminates at Cloudflare. Workers are the public web/API origin; the
  private origin Tunnel to the scorer stays HTTP. Keep Automatic SSL/TLS
  (recommended) or Full; use Full (strict) only where a valid origin certificate
  exists.
- Enable Always Use HTTPS, HSTS (short max-age first), TLS 1.3, minimum TLS
  1.2.
- Disable HTML rewriting (Rocket Loader, email obfuscation) on `api`.
- Set a maximum upload size at the edge: 2 MB web, 4 MB API. Task artifacts
  never pass through the API; they are fetched from R2.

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

Never block WebSocket upgrade requests by method alone; the handshake is a
`GET`.

Rate-limit starting points (tune from observed traffic, then enforce):

| Scope | Suggested start |
| --- | --- |
| `POST /api/auth/*` per IP | 20 requests/minute |
| Mutating API requests per IP | 120 requests/minute |
| Web form submissions per IP | 20 requests/minute |
| WebSocket upgrades per IP | 10 requests/minute |

Exclude `/ws` from generic API limits; the session is one long-lived
connection. Keep a separate connection-attempt limit. Provider callbacks, if
any are introduced later, should use an authenticated path excluded from
generic limits.

## Turnstile

- Create a widget scoped to `pool.glyphq.org`.
- `TURNSTILE_SITE_KEY` is rendered by the web app; `TURNSTILE_SECRET_KEY` is
  used by the pool on sign-up, sign-in, password reset, and any other
  credential-changing form.
- Verify server-side with the token plus the client IP; reject on network
  failure to the verification endpoint (fail closed). Never trust a client
  claim that verification happened.
- Rotate the secret independently of the site key.

## Cache rules

Evaluate in order:

1. **Bypass** — hostname `api.pool.glyphq.org`; paths `/api/*`, `/ws*`,
   `/auth/*`; requests with `Authorization`, `Cookie`, or `Upgrade`; any
   response with `Set-Cookie`; R2 signed URLs and artifact downloads.
2. **Cache static assets** — `pool.glyphq.org` paths `/_app/immutable/*`,
   `/fonts/*`, `/brand/*`, `/favicon*`; edge TTL long (fingerprinted names).
3. **Cache public stats** — explicit public JSON endpoints, edge TTL 60s,
   stale-while-revalidate; never generic HTML that embeds session state.

Do not enable "Cache Everything" for the web origin. Do not cache WebSocket
traffic. Cloudflare closes idle WebSocket connections; the protocol heartbeat
must keep sessions alive through the edge.

## R2

| Bucket | Purpose | Access | Lifecycle |
| --- | --- | --- | --- |
| `glyph-pool-releases` | Miner/scorer binaries, signatures, checksums | Private; optional custom domain `releases.glyphq.org` | Keep releases; versioning on |
| `glyph-pool-task-artifacts` | Content-addressed ANN/task blobs | Private; short-lived signed URLs | Expire unreferenced objects after an agreed window |
| `glyph-pool-backups` | Encrypted Postgres dumps | Private | Retention rules in `docs/BACKUP.md` |

- Public bucket access is off. Releases may use a custom domain with cache
  rules; task artifacts always use signed URLs with short expiry.
- Use separate R2 API tokens per workload (pool, backup job, release CI).
- Set CORS only on `glyph-pool-task-artifacts` if browsers must fetch directly;
  prefer server-side fetch in the pool.
- Enable object versioning/lifecycle where available, and log deletions.

See `docs/BACKUP.md` for dump format, encryption, and restore drills.

## Zero Trust access

- Grafana and any future admin UI are published through a separate Tunnel
  hostname protected by Cloudflare Access, restricted to operator emails or a
  service token. They are not on the public `pool`/`api` hosts and their
  compose ports bind to loopback by default.
- Create one Access service token per CI system; rotate on staff departure.
- Never tunnel Postgres, Redis, or Prometheus. The scorer Tunnel is private and
  protected by Access plus a service token; only the pool Worker calls it.

## Troubleshooting

| Symptom | Check |
| --- | --- |
| `502`/`1033` | origin `cloudflared` connected? scorer healthy? check `scorer` logs on the VPS |
| `524` | pool request exceeded edge timeout; check pool latency and provider retries |
| `1015` | rate limit hit; inspect rule and client behaviour before raising |
| WebSocket closes repeatedly | heartbeat interval vs edge idle timeout; check `flush_interval` and pool logs |
| Turnstile always fails | widget hostname, secret/site key pair, clock skew, verification egress |
| Stale stats | cache rule ordering; purge only the affected URL |
| Certificate error in direct mode | ports 80/443 reachable, ACME challenge not blocked by WAF |

## Scaffold resources already created

These exist in the `main account` account under the `glyphq.org` zone:

| Resource | Name | Notes |
| --- | --- | --- |
| Worker | `glyph-pool-web` | custom domain `pool.glyphq.org`, deployed from `main` |
| R2 bucket | `glyph-pool-releases` | private, release artifacts |
| R2 bucket | `glyph-pool-task-artifacts` | private, content-addressed task data |
| R2 bucket | `glyph-pool-backups` | private, encrypted database dumps |
| Queue | `glyph-pool-payouts` | signer intents; consumer not wired yet |
| Queue | `glyph-pool-provider-retries` | deferred provider retries; consumer not wired yet |

Not provisioned yet: the pool Worker, Durable Object namespaces, Hyperdrive,
Turnstile widget, and the private scorer Tunnel. Those need the pool Worker
entrypoint and a production Postgres connection first.

The SvelteKit web Worker is deployed with Wrangler (`bunx wrangler deploy`)
because the `cf` CLI does not yet support SvelteKit projects. `cf` is used for
auth, DNS, R2, queues, and account operations.
