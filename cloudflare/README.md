# Cloudflare quick reference

Canonical production topology. Full rationale, rules, and troubleshooting live
in [`../docs/CLOUDFLARE.md`](../docs/CLOUDFLARE.md); this page is the operator
checklist.

```
browser ── https://pool.glyphq.org ──> web Worker (glyph-pool-web)
                                         │ same-origin /api/* proxy
                                         ▼
                    https://api.pool.glyphq.org (API_ORIGIN)
                                         │ Cloudflare Tunnel (origin-only)
                                         ▼
                              VPS 127.0.0.1:4000 pool API
                              VPS Postgres / Redis (private)
miner / TUI ── wss://api.pool.glyphq.org/gpp/v1 ──> same tunnel
```

The web is a Cloudflare Worker at `https://pool.glyphq.org`. The browser calls
same-origin `/api/*`, and the Worker proxies to the private `API_ORIGIN`
(`https://api.pool.glyphq.org`). That API hostname is a Cloudflare Tunnel
hostname for the VPS API on `127.0.0.1:4000`; it is not a public VPS port and
there is no Caddy in production. Grafana may use a private tunnel hostname; the scorer is not
deployed and has no application auth, and the payout signer is not implemented. Postgres and Redis
are never exposed.

| Hostname | Origin | Purpose |
| --- | --- | --- |
| `pool.glyphq.org` | `glyph-pool-web` Worker (custom domain) | Web application and same-origin `/api/*` proxy |
| `api.pool.glyphq.org` | Tunnel → `http://127.0.0.1:4000` | Pool HTTP API and miner WebSocket; `API_ORIGIN` |
| `grafana.pool.internal` | Tunnel → `http://127.0.0.1:3001` | Operator dashboard behind Access |

## 1. Tunnel ingress

Production uses one origin-only Tunnel. It carries the API hostname and, when deployed, the private
Grafana hostname. Do not add the unauthenticated scorer. It never carries `pool.glyphq.org`; the web
is a Worker.

Preferred: a remotely-managed Tunnel configured in Zero Trust. Run
`cloudflared` on the VPS as a systemd service with the tunnel token in a
root-owned `0600` environment file (`TUNNEL_TOKEN`); never commit it. The
Compose `tunnel` profile is local/staging developer parity only, consumes
`CLOUDFLARE_TUNNEL_TOKEN`, and fronts local Caddy; it is not a production
deployment path. Ingress rules:

```
api.pool.glyphq.org            -> http://127.0.0.1:4000
grafana.pool.internal          -> http://127.0.0.1:3001   (Access required)
```

Locally-managed alternative for the VPS: use
[`tunnel.yml.example`](tunnel.yml.example) and the generated credentials JSON;
never commit the credentials file. Do not add a `pool.glyphq.org` or web ingress
rule to either form.

With Tunnel, terminate TLS at Cloudflare and keep the API origin plain HTTP.
There is no origin Caddy to configure:

```dotenv
# The pool maps PUBLIC_WEB_URL to BETTER_AUTH_URL and WEB_ORIGIN.
PUBLIC_WEB_URL=https://pool.glyphq.org
COOKIE_DOMAIN=
```

## 2. DNS

- `pool.glyphq.org` is the Worker custom domain. Attach it to the Worker in
  Wrangler or the dashboard; Cloudflare creates the DNS record. Do not create a
  separate CNAME for the web host.
- `api` CNAME `<TUNNEL_UUID>.cfargotunnel.com`, proxied (orange cloud).
- `grafana` CNAMEs to the same Tunnel target, proxied. A `scorer-origin` record is not created until
  the scorer has an authentication design.

Do not create A/AAAA records for the origin host in Tunnel mode. A proxied
record is mandatory: grey-cloud records bypass WAF, Turnstile, and rate limits.

## 3. Edge TLS and HTTP

- Edge TLS terminates at Cloudflare. The Worker is HTTPS end to end from the
  browser's point of view; the Tunnel origin is plain HTTP on loopback.
- Keep **Automatic SSL/TLS** (recommended) or **Full**. Full (strict) applies
  only if an origin certificate is deliberately introduced; the canonical
  Tunnel origin is HTTP.
- Enable **Always Use HTTPS**, HSTS (start with a short max-age), TLS 1.3, and
  minimum TLS 1.2.
- Disable "Rocket Loader" and other HTML rewriting features for the API
  hostname.

## 4. WAF and rate limits

Enable the Cloudflare Managed Ruleset and OWASP Core Ruleset in log mode first,
then enforce. Add rate-limit rules for:

- `POST /api/auth/*` on both `pool.glyphq.org` (browser through the Worker) and
  `api.pool.glyphq.org` (direct TUI clients) — low threshold per IP.
- API mutating methods (`POST`, `PUT`, `PATCH`, `DELETE`) — moderate threshold.
- Web form submissions on `pool.glyphq.org` — low threshold.
- Exclude `/ws` and verified miner source ranges from API limits if the
  protocol uses a single long-lived connection.

Exact limits are policy decisions; see `docs/CLOUDFLARE.md` for starting
values and how to measure them. The API hostname is intentionally reachable
for miner/TUI WebSocket clients, so protect it with WAF and rate limits rather
than Cloudflare Access. Admin and metrics paths stay loopback-only or
allowlisted; never publish Postgres or Redis.

## 5. Turnstile

Turnstile is configured as a site key + secret pair for one widget:

| Value | Where | Notes |
| --- | --- | --- |
| Site key (`TURNSTILE_SITE_KEY`) | Web build (`NEXT_PUBLIC_TURNSTILE_SITE_KEY`) | Rendered by the registration form |
| Secret (`TURNSTILE_SECRET_KEY`) | VPS pool API environment | Server-side verification only |

- Create one widget for `pool.glyphq.org`; both values must come from the same
  widget.
- Enforce server-side verification on sign-up; reject when verification cannot
  be completed (fail closed). Sign-in stays username/password for TUI clients and
  is protected by edge rate limits.
- Rotate the secret and site key together; updating only one side breaks every
  credential-changing form.

## 6. Cache rules

- **Bypass** cache for `api.pool.glyphq.org` entirely, all `/api/*` paths, auth
  routes, WebSocket upgrades, anything with `Set-Cookie`, and R2 signed URLs.
- **Cache** static web assets (`/_next/static/*`, images, fonts) with long edge
  TTLs; Next fingerprints those filenames. Worker asset responses already carry
  immutable headers.
- Public stats may be cached for a short edge TTL (for example 60s) and served
  stale while revalidating; never cache authenticated responses.
- Do not cache task artifacts or ANN payloads in front of the origin.

## 7. R2 buckets

| Bucket | Access | Contents |
| --- | --- | --- |
| `glyph-pool-releases` | Private, optional custom domain | Miner/scorer binaries, checksums, signatures |
| `glyph-pool-task-artifacts` | Private, signed URLs (target) | Content-addressed task/ANN blobs; the current pool serves them from Postgres |
| `glyph-pool-backups` | Private | Encrypted Postgres dumps |

Use separate scoped API tokens per workload; do not reuse the backup token for
task artifacts. Enable object versioning where the plan allows it. See
`docs/BACKUP.md` for backup/restore and `docs/CLOUDFLARE.md` for lifecycle.

## 8. Zero Trust admin

- Put Grafana and any admin surface behind Cloudflare Access, restricted to
  the operator email domain or a service token.
- Do not expose Prometheus, Postgres, Redis, or the unauthenticated scorer through a public
  hostname. The scorer has no application auth; keep it on the private Compose network until an
  authenticated design exists.
- Issue separate Access service tokens for CI; rotate on staff changes.

## 9. Verify

```bash
# Web Worker custom domain
curl -sS -o /dev/null -w '%{http_code}\n' https://pool.glyphq.org/

# Same-origin proxy reaches the VPS API through the Tunnel
curl -sS -o /dev/null -w '%{http_code}\n' https://pool.glyphq.org/api/auth/get-session

# API origin directly (TUI/miner path)
curl -sS -o /dev/null -w '%{http_code}\n' https://api.pool.glyphq.org/healthz
curl -sSI https://api.pool.glyphq.org/healthz | grep -i strict-transport-security
```

`/healthz` is process liveness. `/readyz` (Postgres, migration journal, Redis)
is implemented and used by compose/Docker healthchecks; see `docs/VPS.md` for
the rollout gate.
