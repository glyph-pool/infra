# Cloudflare quick reference

The zone serves two hostnames:

| Hostname | Origin | Purpose |
| --- | --- | --- |
| `pool.glyphq.org` | `caddy:80` | Web application |
| `api.pool.glyphq.org` | `caddy:80` | HTTP API and miner WebSocket |

Full rationale, rules, and troubleshooting live in
[`../docs/CLOUDFLARE.md`](../docs/CLOUDFLARE.md). This page is the operator
checklist.

## 1. Tunnel ingress

Preferred: a remotely-managed Tunnel configured in Zero Trust, connected with
`CLOUDFLARE_TUNNEL_TOKEN` through the compose `tunnel` profile. Ingress rules:

```
pool.glyphq.org      -> http://caddy:80
api.pool.glyphq.org  -> http://caddy:80
```

Locally-managed alternative: use [`tunnel.yml.example`](tunnel.yml.example) and
the generated credentials JSON; never commit the credentials file.

With Tunnel, terminate TLS at Cloudflare and keep the origin plain HTTP:

```dotenv
POOL_SITE_ADDRESS=http://pool.glyphq.org
API_SITE_ADDRESS=http://api.pool.glyphq.org
BIND_ADDR=127.0.0.1
```

## 2. DNS

Create proxied (orange-cloud) records that point at the Tunnel:

- `pool` CNAME `<TUNNEL_UUID>.cfargotunnel.com`
- `api` CNAME `<TUNNEL_UUID>.cfargotunnel.com`

Do not create A/AAAA records for the origin host in Tunnel mode. A proxied
record is mandatory: grey-cloud records bypass WAF, Turnstile, and rate limits.

## 3. Edge TLS and HTTP

- Edge TLS terminates at Cloudflare. With an HTTP origin behind Tunnel, keep
  **Automatic SSL/TLS** (recommended) or choose **Full**; the zone mode does
  not change the local HTTP `Service URL`. Use **Full (strict)** when Caddy
  serves a valid certificate over HTTPS.
- Enable **Always Use HTTPS**, HSTS (start with a short max-age), TLS 1.3, and
  minimum TLS 1.2.
- Disable the "Rocket Loader" and other HTML rewriting features for the API
  hostname.

## 4. WAF and rate limits

Enable the Cloudflare Managed Ruleset and OWASP Core Ruleset in log mode first,
then enforce. Add rate-limit rules for:

- `POST /api/auth/*` on `api.pool.glyphq.org` — low threshold per IP.
- API mutating methods (`POST`, `PUT`, `PATCH`, `DELETE`) — moderate threshold.
- Web form submissions on `pool.glyphq.org` — low threshold.
- Exclude `/ws` and verified miner source ranges from API limits if the
  protocol uses a single long-lived connection.

Exact limits are policy decisions; see `docs/CLOUDFLARE.md` for starting
values and how to measure them.

## 5. Turnstile

- Create a Turnstile widget for `pool.glyphq.org`.
- Put the site key in the web build/runtime configuration and the secret in
  `TURNSTILE_SECRET_KEY` for the pool.
- Enforce server-side verification on sign-up, sign-in, and password reset.
  Reject when verification cannot be completed (fail closed).

## 6. Cache rules

- **Bypass** cache for `api.pool.glyphq.org` entirely, all `/api/*` paths, auth
  routes, WebSocket upgrades, anything with `Set-Cookie`, and R2 signed URLs.
- **Cache** static web assets (`/_app/immutable/*`, images, fonts) with long
  edge TTLs; SvelteKit fingerprints those filenames.
- Public stats may be cached for a short edge TTL (for example 60s) and served
  stale while revalidating; never cache authenticated responses.
- Do not cache task artifacts or ANN payloads in front of the origin.

## 7. R2 buckets

| Bucket | Access | Contents |
| --- | --- | --- |
| `glyph-pool-releases` | Private, optional custom domain | Miner/scorer binaries, checksums, signatures |
| `glyph-pool-task-artifacts` | Private, signed URLs | Content-addressed task/ANN blobs referenced by jobs |
| `glyph-pool-backups` | Private | Encrypted Postgres dumps |

Use separate scoped API tokens per workload; do not reuse the backup token for
task artifacts. Enable object versioning where the plan allows it. See
`docs/BACKUP.md` for backup/restore and `docs/CLOUDFLARE.md` for lifecycle.

## 8. Zero Trust admin

- Put Grafana and any admin surface behind Cloudflare Access, restricted to
  the operator email domain or a service token.
- Do not expose Prometheus, Postgres, Redis, or the scorer through Tunnel.
- Issue separate Access service tokens for CI; rotate on staff changes.

## 9. Verify

```bash
curl -sS -o /dev/null -w '%{http_code}\n' https://pool.glyphq.org/
curl -sS -o /dev/null -w '%{http_code}\n' https://api.pool.glyphq.org/healthz
curl -sSI https://api.pool.glyphq.org/healthz | grep -i strict-transport-security
```
