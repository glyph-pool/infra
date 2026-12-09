# Cloudflare architecture and configuration

Cloudflare is the only public ingress. Caddy answers on the private `edge`
network, and the data plane (Postgres, Redis, scorer) has no route in or out.

```
miner / browser
      |
   Cloudflare edge  (TLS, WAF, rate limits, Turnstile, cache)
      |
  cloudflared  ── outbound tunnel ──>  Caddy :80
      |                                   |        |
      |                                   |        +--> web:3000
      |                                   +-----------> pool:4000
      |
  R2 (releases, task artifacts, backups)  <── pool / operators
```

Direct mode replaces `cloudflared` with a public A/AAAA record and lets Caddy
obtain certificates on 80/443. Everything else is identical.

## DNS

| Record | Type | Target | Proxy |
| --- | --- | --- | --- |
| `pool` | CNAME | `<TUNNEL_UUID>.cfargotunnel.com` | Proxied |
| `api` | CNAME | `<TUNNEL_UUID>.cfargotunnel.com` | Proxied |

Direct mode: `pool` and `api` A/AAAA records point at the host. For the first
Caddy certificate issuance, either keep the records DNS-only until ACME
succeeds (then enable the proxy) or use DNS-01/Cloudflare Origin CA. Proxying
is required for WAF, Turnstile, rate limiting, and cache; enable it with
Full (strict) once Caddy has a valid certificate. Keep a grey-cloud record
only for an explicit, temporary diagnostic or the initial challenge.

## Tunnel

### Remotely-managed tunnel (recommended)

1. Zero Trust → Networks → Tunnels → Create tunnel.
2. Add public hostnames:
   - `pool.glyphq.org` → `http://caddy:80`
   - `api.pool.glyphq.org` → `http://caddy:80`
3. Put the tunnel token in `CLOUDFLARE_TUNNEL_TOKEN` in `.env`.
4. Start with the profile:

```bash
docker compose --env-file .env --profile tunnel up -d
```

The container runs `cloudflared tunnel --no-autoupdate --metrics 0.0.0.0:20241 run`.
Readiness can be checked from another container on the edge network:
`wget -qO- http://cloudflared:20241/ready`; the image is minimal and has no
shell, so compose does not define a healthcheck for it.

### Locally-managed tunnel

1. `cloudflared tunnel login`
2. `cloudflared tunnel create glyph-pool`
3. `cloudflared tunnel route dns glyph-pool pool.glyphq.org`
4. `cloudflared tunnel route dns glyph-pool api.pool.glyphq.org`
5. Copy [`../cloudflare/tunnel.yml.example`](../cloudflare/tunnel.yml.example)
   to `cloudflare/tunnel.yml`, fill in the UUID, and place the credentials JSON
   next to it. Both are gitignored.
6. Add a compose override that mounts both files into the `cloudflared`
   service and runs `tunnel --config /etc/cloudflared/tunnel.yml run`.

With Tunnel, the origin is HTTP:

```dotenv
POOL_SITE_ADDRESS=http://pool.glyphq.org
API_SITE_ADDRESS=http://api.pool.glyphq.org
BIND_ADDR=127.0.0.1
```

`cloudflared` reaches `caddy:80` over the `edge` network. Do not publish Caddy
on a public interface in this mode.

## TLS and HTTP policy

- Edge TLS terminates at Cloudflare. The zone SSL/TLS mode does not change the
  local Tunnel `Service URL`: an HTTP origin stays HTTP regardless of
  Automatic, Full, or Full (strict). Keep Automatic SSL/TLS (recommended) or
  Full; choose Full (strict) when Caddy serves a valid certificate over HTTPS
  (`POOL_SITE_ADDRESS=https://...`).
- Enable Always Use HTTPS, HSTS (short max-age first), TLS 1.3, minimum TLS
  1.2.
- Disable HTML rewriting (Rocket Loader, email obfuscation) on `api`.
- Set a maximum upload size at the edge that matches Caddy: 2 MB web, 4 MB
  API. Task artifacts never pass through the API; they are fetched from R2.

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
- Do not put Postgres, Redis, Prometheus, or the scorer behind a Tunnel.

## Troubleshooting

| Symptom | Check |
| --- | --- |
| `502`/`1033` | cloudflared connected? Caddy healthy? `docker compose logs cloudflared caddy` |
| `524` | pool request exceeded edge timeout; check pool latency and provider retries |
| `1015` | rate limit hit; inspect rule and client behaviour before raising |
| WebSocket closes repeatedly | heartbeat interval vs edge idle timeout; check `flush_interval` and pool logs |
| Turnstile always fails | widget hostname, secret/site key pair, clock skew, verification egress |
| Stale stats | cache rule ordering; purge only the affected URL |
| Certificate error in direct mode | ports 80/443 reachable, ACME challenge not blocked by WAF |
