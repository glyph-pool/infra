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
| `grafana.pool.internal` | Not deployed; Tunnel → `http://127.0.0.1:3001` when added | Operator dashboard behind Access |

Production currently has exactly one Tunnel ingress rule for `api.pool.glyphq.org`
plus the catch-all 404. Do not add grafana ingress or DNS until an Access
application exists.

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
grafana.pool.internal          -> http://127.0.0.1:3001   (not deployed; Access required)
```

The API rule carries origin settings in the remote body
([`tunnel.remote.json.example`](tunnel.remote.json.example)) and in the
locally-managed [`tunnel.yml.example`](tunnel.yml.example):

| Setting | Value | Why |
| --- | --- | --- |
| `connectTimeout` | `5s` | Fail fast while the API restarts; loopback connects are immediate. |
| `tcpKeepAlive` | `30s` | Keep the origin socket path warm. |
| `keepAliveTimeout` | `90s` | Matches the Tunnel default; does not limit WebSocket sessions. |
| `httpHostHeader` | `api.pool.glyphq.org` | Deterministic origin Host. |
| `http2Origin` | `false` | The origin is plain HTTP and WebSocket upgrades use HTTP/1.1. |

Remotely-managed tunnel JSON uses **integer seconds** for duration fields
(`5`, `30`, `90`); the locally-managed YAML uses durations (`5s`, `30s`, `90s`).
Do not copy the YAML strings into a `cf` API body. See
[`../docs/CLOUDFLARE.md`](../docs/CLOUDFLARE.md) for the read-only audit and
the exact `cf tunnels config update --dry-run` command.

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

- `pool` is the Worker custom domain: a proxied `AAAA 100::` record created by
  Wrangler. Attach it to the Worker in Wrangler or the dashboard; do not create a
  separate CNAME for the web host.
- `api.pool` CNAME `<TUNNEL_UUID>.cfargotunnel.com`, proxied (orange cloud).
  Production has this exact record; its target is the `glyph-pool-vps` Tunnel.
- No `grafana` record is created yet. When Grafana is deployed, create its
  proxied CNAME to the same Tunnel at the same time as the Access application.
  A `scorer-origin` record is not created until the scorer has an authentication
  design.

Do not create A/AAAA records for the origin host in Tunnel mode. A proxied
record is mandatory: grey-cloud records bypass WAF, Turnstile, and rate limits.
A proxied CNAME may resolve to Cloudflare addresses; verify the record through
the API, not only with `dig`.

```bash
cf dns records list --zone glyphq.org -q | \
  jq -r '.[] | select(.name | startswith("api.pool") or startswith("grafana") or . == "pool.glyphq.org") | [.name,.type,.content,(.proxied|tostring)] | @tsv'
```

## 3. Edge TLS and HTTP

- Edge TLS terminates at Cloudflare. The Worker is HTTPS end to end from the
  browser's point of view; the Tunnel origin is plain HTTP on loopback.
- Keep **Automatic SSL/TLS** (recommended) or **Full**. Production currently
  runs **Full**, which works because the Tunnel does not use a public origin
  port. Full (strict) applies only if an origin certificate is deliberately
  introduced; the canonical Tunnel origin is HTTP.
- Enable **Always Use HTTPS**, HSTS (start with a short max-age), TLS 1.3, and
  minimum TLS 1.2. Always Use HTTPS, TLS 1.2+, TLS 1.3, HTTP/2, HTTP/3, and
  the zone WebSockets toggle are on today; **HSTS is still disabled** (audited
  2026-12-10), so the HSTS check below fails until it is enabled.
- Disable "Rocket Loader" and other HTML rewriting features for the API
  hostname. Rocket Loader is off; Brotli is on.
- Keep HTTP/2 to the origin off (`http2Origin: false`). Edge HTTP/2/3 is
  independent; the WebSocket handshake to `api.pool` must use an HTTP/1.1
  `Upgrade` request (an HTTP/2 attempt is forwarded as a plain GET and returns
  `426`).
- Do not enable Cache Everything. The zone cache level is the API value
  `aggressive`, which maps to the dashboard's **Standard** query-string
  behaviour, not to cache-everything.

## 4. WAF and rate limits

**Audit 2026-12-10:** the zone has no `http_request_firewall_custom` entrypoint
and no `http_ratelimit` entrypoint, so no custom WAF rules or rate limits are
currently enforced. The Cloudflare Managed Free Ruleset is listed in the
zone's managed catalog but is not deployed as a request-firewall entrypoint.
Treat the rules below as required configuration, not as something already
running.

Enable the Cloudflare Managed Ruleset and OWASP Core Ruleset in log mode first,
then enforce. Add rate-limit rules for:

- `POST /api/auth/*` on both `pool.glyphq.org` (browser through the Worker) and
  `api.pool.glyphq.org` (direct TUI clients) — low threshold per IP.
- API mutating methods (`POST`, `PUT`, `PATCH`, `DELETE`) — moderate threshold.
- Web form submissions on `pool.glyphq.org` — low threshold.
- `GET /gpp/v1` WebSocket handshakes — a separate connection-attempt limit,
  not a generic API limit.

Exclude WebSocket handshakes and established-session traffic from generic API
limits. Cloudflare inspects only the initial HTTP 101 request; frames on an
established WebSocket are not requests and cannot be rate-limited per frame.
A representative generic-API exclusion:

```txt
http.host eq "api.pool.glyphq.org"
and not starts_with(http.request.uri.path, "/gpp/")
and not any(http.request.headers["upgrade"][*] contains "websocket")
```

Do not add a custom rule that blocks `GET` or `Upgrade` on `/gpp/v1`; the
handshake is a `GET` with `Upgrade: websocket`. Test every rule in log mode
against a real miner connection before enforcing it. Exact limits and starting
values are in [`../docs/CLOUDFLARE.md`](../docs/CLOUDFLARE.md). The API hostname
is intentionally reachable for miner/TUI WebSocket clients, so protect it with
WAF and rate limits rather than Cloudflare Access. Admin and metrics paths stay
loopback-only or allowlisted; never publish Postgres or Redis.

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
  is protected by edge rate limits; those limits are not deployed yet (§4).
- Rotate the secret and site key together; updating only one side breaks every
  credential-changing form.

## 6. Cache rules

Production has one zone Cache Rule, `Glyph API public read cache` (phase
`http_request_cache_settings`): it caches `GET /v1/*` reads according to the
origin's `Cache-Control`, excluding `/v1/stream`, `/v1/ws`, `/v1/live/`, and
`/v1/webhooks`. `/gpp/*` is not matched. WebSocket upgrade requests bypass the
cache by design; the observed 101 response carries `cf-cache-status: DYNAMIC`.

- Add an explicit higher-priority **Bypass cache** rule for
  `api.pool.glyphq.org` covering `/gpp/*`, `/api/*`, `/auth/*`, requests with
  `Upgrade: websocket`, requests with `Cookie`/`Authorization`, and responses
  with `Set-Cookie`. This is defence in depth, not a fix for a current cache
  hit: `/gpp/v1` is not cached today.
- Keep the existing `GET /v1/*` origin-controlled rule only for public reads.
  Never enable Cache Everything on the API host.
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

- **Audit 2026-12-10:** the Access applications list is empty. That is correct
  for the API hostname, which must stay outside Access because miners and TUI
  clients authenticate inside the GPP/1 handshake. Do not add an Access
  application, route-level `access.required`, or service-token policy to
  `api.pool.glyphq.org`.
- Grafana is not deployed and has no ingress or DNS record. When it is added,
  create the Access application first, restricted to the operator email domain
  or a service token; only then add the Tunnel route and the proxied CNAME.
- Do not expose Prometheus, Postgres, Redis, or the unauthenticated scorer
  through a public hostname. The scorer runs privately and has no application
  auth; keep it on the private Compose network until an authenticated design
  exists.
- Issue separate Access service tokens for CI; rotate on staff changes.

## 9. Verify

```bash
# Web Worker custom domain
curl -sS -o /dev/null -w '%{http_code}\n' https://pool.glyphq.org/

# Same-origin proxy reaches the VPS API through the Tunnel
curl -sS -o /dev/null -w '%{http_code}\n' https://pool.glyphq.org/api/auth/get-session

# API origin directly (TUI/miner path)
curl -sS -o /dev/null -w '%{http_code}\n' https://api.pool.glyphq.org/healthz
curl -sS -o /dev/null -w '%{http_code}\n' https://api.pool.glyphq.org/readyz

# WebSocket handshake: expect 101, then curl times out because the socket stays open.
# Use HTTP/1.1; an HTTP/2 attempt to the same path returns 426.
curl -sS -D - -o /dev/null --http1.1 --max-time 3 \
  -H 'Connection: Upgrade' -H 'Upgrade: websocket' \
  -H 'Sec-WebSocket-Version: 13' \
  -H 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==' \
  https://api.pool.glyphq.org/gpp/v1 2>/dev/null | awk 'NR==1 {print $2}'

# A plain GET on the WebSocket path must be rejected, not upgraded.
curl -sS -o /dev/null -w '%{http_code}\n' https://api.pool.glyphq.org/gpp/v1

# Cache state: public status is BYPASS (origin sends no-store).
curl -sS -D - -o /dev/null https://api.pool.glyphq.org/v1/public/status | grep -i cf-cache-status

# HSTS is disabled today; this line starts returning a header only after it is enabled.
curl -sSI https://api.pool.glyphq.org/healthz | grep -i strict-transport-security
```

Read-only Cloudflare audit commands and expected results are in
[`../docs/CLOUDFLARE.md`](../docs/CLOUDFLARE.md).

`/healthz` is process liveness. `/readyz` (Postgres, migration journal, Redis)
is implemented and used by compose/Docker healthchecks; see `docs/VPS.md` for
the rollout gate.

## 10. Fallback

If `api.pool.glyphq.org` fails while `curl -fsS http://127.0.0.1:4000/readyz`
is 200, do **not** delete the Tunnel, DNS record, or ingress rule. The API path
has no public origin port; removing the only route turns a routing incident into
an outage. Check connector health, revert the last Tunnel configuration, and
restart `cloudflared` as described in `docs/CLOUDFLARE.md` § Fallback plan.
A direct-origin emergency path requires explicit approval and a Cloudflare IP
allowlist; it is not the default response.
