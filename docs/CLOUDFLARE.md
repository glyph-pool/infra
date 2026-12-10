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
- **Scorer / payout signer / Grafana**: the scorer runs privately on the VPS but
  has no application authentication, so it is not tunneled and has no public
  hostname. The payout signer is not implemented. Grafana is not deployed; if it
  is added it uses a private Access-protected hostname.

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
      |                           scorer :4100 (private; not tunneled)
      |                           payout signer (not implemented)
      |                           Grafana :3001 (not deployed; Access when added)
      └── R2 artifacts
```

There is no public origin for the web or the API. The VPS receives no inbound
ports; `cloudflared` dials out. The web has no Cloudflare Tunnel ingress rule.
Caddy exists only in the local Docker Compose developer stack (see
`docs/DEPLOY.md`); it is not deployed to the VPS and is not part of production.

A Worker + Durable Objects pool implementation does not exist in this
repository. Do not treat it as a deployment target or assume Hyperdrive or
Durable Object namespaces are provisioned.

## Production audit (2026-12-10)

Read-only audit with `cf`; no production mutation was made. The endpoint is
live: `wss://api.pool.glyphq.org/gpp/v1` completed an HTTP/1.1 WebSocket
upgrade (`101`) and a no-auth probe was closed by the pool with code `4000`
after its 10-second handshake timeout. That is the expected GPP/1 behaviour for
a connection that never sends `hello`.

| Item | Observed | Follow-up |
| --- | --- | --- |
| Tunnel | `glyph-pool-vps`, remote config, status `healthy`, four connectors (fra03/10/18/20), client `2026.12.0` | Keep multi-connector; no change needed |
| Ingress | `api.pool.glyphq.org → http://127.0.0.1:4000`, then `http_status:404`. No `originRequest` overrides | Adopt the origin settings in `tunnel.remote.json.example` |
| DNS | `api.pool` CNAME `<TUNNEL_ID>.cfargotunnel.com`, proxied; `pool` proxied `AAAA 100::` Worker domain | Correct; do not add A/AAAA for `api.pool` |
| WebSocket | HTTP/1.1 upgrade `101`, `cf-cache-status: DYNAMIC`; HTTP/2 upgrade attempt `426`; plain GET `426` | Keep `http2Origin: false`; clients use HTTP/1.1 for the handshake |
| TLS / HTTP | SSL mode `Full`, Always Use HTTPS on, TLS 1.2 minimum, TLS 1.3 on, HTTP/2 and HTTP/3 on, zone WebSockets on | HSTS is **off** — enable it |
| Cache | One rule, `Glyph API public read cache`, caches `GET /v1/*` per origin headers; `/v1/public/status` returns `no-store` → `BYPASS`; `/gpp/*` is not matched | Add an explicit `/gpp/*` + `Upgrade` bypass rule |
| WAF | No `http_request_firewall_custom` entrypoint; managed Free ruleset not deployed as a request entrypoint | Enable managed rules in log mode, then enforce |
| Rate limits | No `http_ratelimit` entrypoint | Add auth, mutating-route, form, and handshake limits |
| Access | No Access applications; `api.pool` has no Access requirement | Correct; never add Access to `api.pool` |
| Scorer | Reported `ready` in `/v1/public/status`; no tunnel hostname | Keep private; do not tunnel until it authenticates |

The only production changes implied by this audit are edge policy (HSTS, WAF,
rate limits, the explicit cache bypass) and the optional `originRequest`
adoption on the Tunnel. None were applied here. Exact read-only commands are in
[Audit commands](#audit-commands).

There is no evidence that supports removing the Tunnel hostname: the public
`101` handshake and `/readyz` 200 are the current canary. A removal proposal
must first reproduce a failure with the Tunnel config unchanged and show a
verified alternative endpoint; "the Worker still serves the web" is not a
substitute for the API/WebSocket path.

## DNS

| Record | Type | Target | Proxy | Status |
| --- | --- | --- | --- | --- |
| `pool` | Worker custom domain | `glyph-pool-web` Worker (proxied `AAAA 100::`) | Proxied by Cloudflare | Live |
| `api.pool` | CNAME | `<TUNNEL_UUID>.cfargotunnel.com` | Proxied | Live |
| `grafana` | CNAME | not created | Proxied, Access when added | Not deployed |

`pool` is attached to the Worker as a custom domain; Wrangler manages the DNS
record. Do not also create a CNAME for `pool`. `api.pool` is a proxied CNAME to
the `glyph-pool-vps` Tunnel and must not expose a public origin port. There is no
`grafana` record yet; create it only together with the Access application. There
is no scorer hostname until the scorer gains an authentication mechanism; do
not publish its unauthenticated port.

A proxied CNAME may resolve to Cloudflare addresses, so `dig` is not proof of
the Tunnel target. Verify through the API:

```bash
cf dns records list --zone glyphq.org -q | \
  jq -r '.[] | [.name,.type,.content,(.proxied|tostring),(.ttl|tostring)] | @tsv' | sort
```

Do not create A/AAAA records for `api.pool`; a grey-cloud record bypasses WAF,
rate limits, and the Tunnel. `api.glyphq.org` is a separate legacy host, not the
pool API; do not repoint it at this Tunnel.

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

The Tunnel exposes origin services; it does not publish the web. Production
uses one remotely-managed Tunnel named `glyph-pool-vps`; its config source is
Cloudflare, it has four connectors, and it carries only the API hostname today.

### Remotely-managed tunnel (production)

Desired origin body: [`../cloudflare/tunnel.remote.json.example`](../cloudflare/tunnel.remote.json.example).
It mirrors the locally-managed [`../cloudflare/tunnel.yml.example`](../cloudflare/tunnel.yml.example).
Duration fields in the remote API body are **integer seconds**
(`"connectTimeout": 5`); the YAML form uses Go durations (`5s`).

```json
{
  "config": {
    "ingress": [
      {
        "hostname": "api.pool.glyphq.org",
        "service": "http://127.0.0.1:4000",
        "originRequest": {
          "connectTimeout": 5,
          "tcpKeepAlive": 30,
          "keepAliveTimeout": 90,
          "httpHostHeader": "api.pool.glyphq.org",
          "http2Origin": false
        }
      },
      { "service": "http_status:404" }
    ],
    "warp-routing": { "enabled": false }
  }
}
```

The live Tunnel currently has the same two ingress entries **without**
`originRequest` overrides, so cloudflared defaults apply (`connectTimeout 30s`,
`keepAliveTimeout 90s`, `tcpKeepAlive 30s`, `http2Origin false`). Adopting the
body above is a low-risk, explicit tightening (5s loopback connect, deterministic
Host, HTTP/1.1 origin); it is optional and was not applied during this audit.

- `api.pool.glyphq.org` → `http://127.0.0.1:4000` is public because miner/TUI
  clients connect directly. Protect it with WAF and rate limits, **not** Access.
- `grafana.pool.internal` is not in the Tunnel. Add it only with a Cloudflare
  Access application and a proxied DNS record in the same change.
- Do not add `pool.glyphq.org`, the web origin, the scorer, Postgres, Redis, or
  Prometheus to this Tunnel.
- Put the tunnel token in the VPS systemd environment file, never in the repo.
  See `docs/VPS.md` § Cloudflare Tunnel for the unit; `TUNNEL_TOKEN` is read
  from the environment so it is absent from `ps` output.

Apply the body only after a dry run and a backup of the current config:

```bash
# Read-only: current body, for rollback and comparison
cf tunnels config get <TUNNEL_ID>

# Validate the request shape without executing (this audit ran this)
cf tunnels config update <TUNNEL_ID> --dry-run \
  --body "$(cat infra/cloudflare/tunnel.remote.json.example)"

# The actual change is a deliberate operator action, not part of the audit:
# cf tunnels config update <TUNNEL_ID> \
#   --body "$(cat infra/cloudflare/tunnel.remote.json.example)"
```

After any Tunnel config change, verify the connector stays healthy and the
WebSocket handshake still returns `101` before ending the change window.

### Locally-managed tunnel

Use [`../cloudflare/tunnel.yml.example`](../cloudflare/tunnel.yml.example) with
a generated credentials JSON on a host that cannot use a tunnel token. Never
commit the credentials file. The ingress and origin parameters are the same as
the remote body above; Grafana is commented out.

### Ingress validation

`cloudflared` can validate both forms without contacting Cloudflare:

```bash
# YAML (replace the placeholder first; credentials are not required for validation)
sed 's/REPLACE_WITH_TUNNEL_UUID/<uuid>/' infra/cloudflare/tunnel.yml.example >/tmp/config.yml
docker run --rm -v /tmp/config.yml:/etc/cloudflared/config.yml:ro \
  cloudflare/cloudflared:latest tunnel --config /etc/cloudflared/config.yml ingress validate

# Remote API body -> cloudflared ingress form
JSON="$(jq -c '{ingress: .config.ingress}' infra/cloudflare/tunnel.remote.json.example)"
docker run --rm cloudflare/cloudflared:latest tunnel ingress validate --json "$JSON"
```

Both forms currently report `OK`.

### Local/staging tunnel

The Compose `tunnel` profile is for local and staging parity only. It tunnels
Caddy on the private compose network. It is not a production deployment path
and its ingress rules do not apply to the VPS. See `docs/DEPLOY.md` §6.

## TLS and HTTP policy

- Edge TLS terminates at Cloudflare for the Worker and for the Tunnel
  hostname. The Tunnel origin (`127.0.0.1:4000`) is plain HTTP on loopback.
  Keep Automatic SSL/TLS (recommended) or Full; use Full (strict) only where a
  valid origin certificate and HTTPS origin exist, which is not the canonical
  Tunnel setup. Production currently runs **Full**, with Always Use HTTPS on,
  minimum TLS 1.2, TLS 1.3 on, HTTP/2 and HTTP/3 on, and the zone WebSockets
  toggle on.
- HSTS is **disabled** in production (`security_header` audit, 2026-12-10).
  Enable it with a short `max-age` first and raise it after clients are known to
  use HTTPS. This is a browser-only header; it does not affect the GPP/1
  handshake.
- Disable HTML rewriting (Rocket Loader, email obfuscation) on `api`. Rocket
  Loader is off; Brotli is on.
- Keep HTTP/2 to the origin **off** (`http2Origin: false`). Edge HTTP/2 and
  HTTP/3 are independent of the origin. The API origin is HTTP, and WebSocket
  upgrades require an HTTP/1.1 `Upgrade` request. An HTTP/2 request carrying
  `Upgrade` headers is forwarded to the pool as a plain GET and returns `426`;
  a real GPP client must negotiate HTTP/1.1 for the handshake.
- Set a maximum upload size at the edge: 2 MB web, 4 MB API. Task artifacts are
  not inlined into jobs; miners fetch them from `GET /v1/tasks/:sha256` over
  HTTPS. The current runtime serves them from Postgres; R2 signed URLs are the
  target.
- Cloudflare's documented per-request edge limits are Proxy Read Timeout 125s
  and Proxy Write Timeout 30s, with a 900s fixed Proxy Idle Timeout. These do
  not cap an established WebSocket session, but they do bound the handshake and
  ordinary API requests. A 524 means the API did not respond in time; check the
  pool before raising anything.

## WebSocket and GPP

`wss://api.pool.glyphq.org/gpp/v1` is the only public mining entry point (alias
`/v1/ws`). It is a direct Tunnel path; the Worker does not proxy it.

- **Handshake**: HTTP/1.1 `GET` with `Upgrade: websocket`. Cloudflare Tunnel
  supports WebSockets and forwards the upgrade to `127.0.0.1:4000`. Verified
  from the public internet: `101 Switching Protocols`, then the pool closed a
  no-auth connection with code `4000` after 10s. A plain GET returns `426`.
- **HTTP/2**: do not force HTTP/2 on the WebSocket handshake. HTTP/2 attempts
  arrive as plain GETs and return `426`; `http2Origin` stays `false`. Normal API
  requests still use HTTP/2 or HTTP/3 at the edge.
- **Idle timeout**: Cloudflare closes a WebSocket when no data flows in either
  direction for an idle period (Enterprise can tune it; non-Enterprise cannot).
  GPP/1 already handles this: the pool sends RFC 6455 control pings every
  `welcome.heartbeat.intervalMs`, default 15s and bounded 5–60s. Keep the
  configured interval comfortably below the edge idle window; never raise it
  above 60s. The pool's own `heartbeat.timeoutMs` default is 45s. Cloudflare
  does not publish a fixed non-Enterprise number; the 15s default is well below
  the historical 100s edge idle window.
- **WAF and rate limits**: only the initial 101 request is an HTTP request.
  Managed/custom rules and rate limits inspect that handshake; frames are not
  inspected and cannot be rate-limited per frame. Do not challenge or block
  `GET` + `Upgrade` on `/gpp/v1`.
- **Cache**: WebSocket upgrades bypass cache. `/gpp/*` is not matched by the
  `GET /v1/*` cache rule; the observed 101 response is
  `cf-cache-status: DYNAMIC`. Add the explicit bypass rule in § Cache rules as
  defence in depth.
- **Reconnects**: Cloudflare may restart edge servers during a release, and the
  pool may close an unhealthy session. Miners must reconnect with backoff and
  use the GPP/1 resume token when granted. A 1006 close with no handshake
  response points at the edge/WAF; a 4000/4001 close means the pool accepted the
  socket and rejected the application handshake.
- **Tunnel transport**: the connector's QUIC-vs-HTTP/2 choice
  (`--protocol auto`) carries WebSocket frames either way. Do not set a
  WebSocket-specific `proxyType`; the API is a normal HTTP service.

## WAF

**Current state (2026-12-10):** the zone has no
`http_request_firewall_custom` entrypoint and no `http_ratelimit` entrypoint.
No custom WAF rules and no rate limits are enforced. The Cloudflare Managed
Free Ruleset is present in the managed catalog but not deployed as an entrypoint.
This is a security gap, not a deliberate exception.

Enable the Cloudflare Managed Ruleset and OWASP Core Ruleset in log mode first,
review matches against real miner traffic, then enforce. Managed rules do
inspect the initial WebSocket handshake like any HTTP request; they do not
inspect frames after the 101.

Custom rules worth having from day one:

- Block non-`GET`/`HEAD`/`OPTIONS` requests to static asset paths.
- Challenge requests with malformed or missing `Content-Type` on mutating API
  routes. Exclude the WebSocket path, which is a GET and has no body.
- Block requests to admin-looking paths on the public hosts (`/admin`,
  `/grafana`, `/.env`, `/.git`).
- Allow only expected methods on `/api/auth/*` (`GET`, `POST`).
- Restrict `/metrics` and admin API paths to loopback/allowlisted sources; they
  are not public endpoints.

Never block WebSocket upgrade requests by method alone; the handshake is a
`GET`. For any rule that targets `GET` broadly, add:

```txt
not (http.host eq "api.pool.glyphq.org"
     and starts_with(http.request.uri.path, "/gpp/")
     and any(http.request.headers["upgrade"][*] contains "websocket"))
```

Rate-limit starting points (tune from observed traffic, then enforce):

| Scope | Suggested start |
| --- | --- |
| `POST /api/auth/*` per IP (web Worker and API hosts) | 20 requests/minute |
| Mutating API requests per IP | 120 requests/minute |
| Web form submissions per IP | 20 requests/minute |
| WebSocket handshakes (`GET /gpp/v1`) per IP | 10 requests/minute, 10s mitigation |

Exclude `/gpp/*` and any request with `Upgrade: websocket` from the generic API
limits; the session is one long-lived connection and its frames are not
requests. Keep a separate handshake limit instead, and raise it for known shared
miner egress (NAT) after measuring. A representative generic API filter:

```txt
http.host eq "api.pool.glyphq.org"
and not starts_with(http.request.uri.path, "/gpp/")
and not any(http.request.headers["upgrade"][*] contains "websocket")
```

Use log mode first for every rule; a challenge or block on the handshake
presents to miners as a failed connection before GPP/1 starts. Provider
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
  protected by edge rate limits (none are deployed yet; see § WAF).

## Cache rules

**Current state (2026-12-10):** one zone Cache Rule, `Glyph API public read
cache`, in `http_request_cache_settings`:

```txt
http.request.method eq "GET"
and starts_with(http.request.uri.path, "/v1/")
and not starts_with(http.request.uri.path, "/v1/stream")
and not starts_with(http.request.uri.path, "/v1/ws")
and not starts_with(http.request.uri.path, "/v1/live/")
and not starts_with(http.request.uri.path, "/v1/webhooks")
```

It sets `cache: true` with edge and browser TTL `respect_origin`. It does not
match `/gpp/*`, auth routes, or mutations. The zone cache level is the API value
`aggressive`, which maps to the dashboard's **Standard** query-string behaviour;
it is not Cache Everything.

Observed header evidence:

- `GET /v1/public/status` → `cache-control: no-store`, `cf-cache-status: BYPASS`.
- WebSocket 101 on `/gpp/v1` → `cf-cache-status: DYNAMIC`.

Evaluate in order:

1. **Bypass** — add a higher-priority rule for `api.pool.glyphq.org` covering
   `/gpp/*`, `/api/*`, `/auth/*`, requests with `Upgrade: websocket`, requests
   with `Cookie`/`Authorization`, and responses with `Set-Cookie`. Planned
   expression (extend in the dashboard for cookies/authorization):

   ```txt
   http.host eq "api.pool.glyphq.org"
   and (starts_with(http.request.uri.path, "/gpp/")
        or starts_with(http.request.uri.path, "/api/")
        or starts_with(http.request.uri.path, "/auth/")
        or any(http.request.headers["upgrade"][*] contains "websocket"))
   ```

   WebSocket upgrades already bypass cache by Cloudflare behaviour; this rule is
   defence in depth, not a fix for a current cache hit.
2. **Cache static assets** — `pool.glyphq.org` paths `/_next/static/*`,
   `/fonts/*`, `/brand/*`, `/favicon*`; edge TTL long (fingerprinted names).
3. **Cache public stats** — explicit public JSON endpoints, edge TTL 60s,
   stale-while-revalidate; never generic HTML that embeds session state.

Do not enable "Cache Everything" for the Worker or API origin. Do not cache
WebSocket traffic, authenticated responses, task artifacts, or ANN payloads in
front of the origin. Cloudflare closes idle WebSocket connections; the GPP/1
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

- **Current state (2026-12-10):** no Access applications exist. That is correct
  for `api.pool.glyphq.org`, which must remain outside Access because GPP/1
  authenticates with a rig token inside the WebSocket handshake. Do not add an
  Access application, route-level `access.required`, or service-token policy to
  the API hostname.
- Grafana and any future admin UI are published through separate Tunnel
  hostnames protected by Cloudflare Access, restricted to operator emails or a
  service token. Grafana is not deployed today; create its Access application
  and policy before adding its ingress or DNS. Admin surfaces are not on the
  public `pool`/`api` hosts and their compose ports bind to loopback by default.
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
| `404` from Cloudflare with the connector healthy | ingress hostname does not match the request Host; compare `cf tunnels config get` with the DNS record |
| WebSocket handshake `426` | the client used HTTP/2 or omitted `Upgrade`; retry with HTTP/1.1 `Upgrade: websocket` |
| WebSocket closes `101`→`4000` | pool accepted the socket but no `hello` arrived within 10s; this is expected for a no-auth probe |
| WebSocket closes `101`→`4001`/`4003` | GPP/1 auth or version rejection, not a Tunnel fault; check rig token and protocol version |
| WebSocket `403`/challenge before `101` | WAF custom/rate-limit rule or managed rule matched the handshake; inspect firewall events and exclude `/gpp/*` |
| WebSocket `1006` or repeated reconnects | edge idle timeout vs heartbeat, connector restart, or client network; check `welcome.heartbeat.intervalMs` (≤60s) and pool logs |
| `524` | pool request exceeded edge Proxy Read Timeout (125s); check pool latency and provider retries |
| `1015` | rate limit hit; inspect rule and client behaviour before raising |
| Missing `strict-transport-security` | HSTS is disabled in the zone; enable it (short max-age first) |
| Turnstile always fails | widget hostname, site/secret pair, clock skew, verification egress |
| Stale stats | cache rule ordering; purge only the affected URL |
| Certificate error | Worker custom domain/Tunnel DNS state; ports 80/443 are not required on the origin in Tunnel mode |

## Fallback plan

The Tunnel is the only public path to the API. There is no public origin port,
so deleting ingress or DNS is never a recovery step. Use this order:

1. **Prove where the failure is.** Locally `curl -fsS
   http://127.0.0.1:4000/readyz` and
   `curl -sS -o /dev/null -w '%{http_code}\n' http://127.0.0.1:4000/gpp/v1`
   (expect `426`, not a connection error). Then compare the public path:
   `https://api.pool.glyphq.org/readyz` and a 101 handshake. If local is healthy
   and public fails, the fault is in the Tunnel, edge policy, or DNS — not the
   pool.
2. **Check the connector.** `cf tunnels get <TUNNEL_ID>` must report `healthy`
   with at least one connector; on the VPS, `systemctl status
   cloudflared-glyph-pool` and `journalctl -u cloudflared-glyph-pool -n 200`.
   Restart once. The Tunnel is designed for multiple connectors; a second
   connector only helps if it can reach `127.0.0.1:4000` (same host or private
   route to the API), so a random replacement host is not a fallback.
3. **Revert the last config change.** The last-known-good remote body during
   this audit was:

   ```json
   {"config":{"ingress":[
     {"service":"http://127.0.0.1:4000","hostname":"api.pool.glyphq.org"},
     {"service":"http_status:404"}
   ],"warp-routing":{"enabled":false}}}
   ```

   Apply it with `cf tunnels config update <TUNNEL_ID> --body '<json>'` only
   after `--dry-run`, then re-check `101`. This restores the known-working
   ingress with cloudflared defaults.
4. **Revert only the offending edge rule.** If a WAF or rate-limit rule blocks
   the handshake, put that rule in log mode or add the `/gpp/*` exclusion. Do
   not disable the managed ruleset globally. If a cache rule is suspected,
   bypass `/gpp/*` for the affected hostname and purge only that URL.
5. **Do not remove the endpoint.** The public API hostname is the Worker's
   `API_ORIGIN` and the miner/TUI endpoint. A client-side fallback is a
   configuration change (Worker `API_ORIGIN`, miner `--server`/config), not a
   DNS deletion. If a second hostname is needed, create a second Tunnel and
   hostname, verify 101 there, then repoint clients.
6. **Emergency direct origin is not the default.** Publishing `:4000` requires
   explicit approval, a firewall allowlist of Cloudflare IP ranges, a dedicated
   hostname, and TLS; it re-exposes the API and must be time-boxed and removed
   after recovery. Prefer restoring the Tunnel.

Recovery gate: `cf tunnels get` healthy, `101` handshake from the public
internet, `/readyz` 200 through the Tunnel, and a canary miner session with
`welcome` + `ready` before ending the incident.

## Audit commands

Read-only commands used for this audit, with the observed result:

```bash
cf tunnels list                                   # glyph-pool-vps, healthy, 4 connections
cf tunnels get <TUNNEL_ID>                        # status healthy, config_src cloudflare
cf tunnels config get <TUNNEL_ID>                 # api ingress + 404; no originRequest
cf dns records list --zone glyphq.org -q          # api.pool CNAME proxied to cfargotunnel
cf zones settings get ssl --zone glyphq.org -q                # full
cf zones settings get always_use_https --zone glyphq.org -q   # on
cf zones settings get min_tls_version --zone glyphq.org -q    # 1.2
cf zones settings get tls_1_3 --zone glyphq.org -q            # zrt (on)
cf zones settings get websockets --zone glyphq.org -q         # on
cf zones settings get http2 --zone glyphq.org -q              # on
cf zones settings get http3 --zone glyphq.org -q              # on
cf zones settings get security_header --zone glyphq.org -q    # HSTS disabled
cf zones settings get cache_level --zone glyphq.org -q        # aggressive (API name for Standard)
cf rulesets list --zone glyphq.org                # one cache rule; managed ruleset catalog entries
cf rulesets get <CACHE_RULESET_ID> --zone glyphq.org          # GET /v1/* cache expression
cf rulesets entrypoint get http_request_firewall_custom --zone glyphq.org  # 404: none
cf rulesets entrypoint get http_ratelimit --zone glyphq.org                # 404: none
cf zero-trust access applications list            # empty
```

The only mutating command in this document is the commented
`cf tunnels config update`. The `--dry-run` form was executed and changed
nothing.

## Scaffold resources already created

These exist in the Cloudflare account under the `glyphq.org` zone:

| Resource | Name | Notes |
| --- | --- | --- |
| Worker | `glyph-pool-web` | custom domain `pool.glyphq.org`, deployed from `main` |
| Tunnel | `glyph-pool-vps` | remote config, healthy, four connectors; API hostname only |
| R2 bucket | `glyph-pool-releases` | private, release artifacts |
| R2 bucket | `glyph-pool-task-artifacts` | private, content-addressed task data |
| R2 bucket | `glyph-pool-backups` | private, encrypted database dumps |
| Queue | `glyph-pool-payouts` | signer intents; consumer not wired yet |
| Queue | `glyph-pool-provider-retries` | deferred provider retries; consumer not wired yet |

Not provisioned: the private Grafana hostname and its Access application, WAF
custom/rate-limit rules, and the payout signer. The scorer runs privately on the
VPS and is not tunneled. The pool is the VPS service documented in
`docs/VPS.md`. Hyperdrive and Durable Objects are not part of the canonical
topology.

The Next.js web Worker is built and deployed with the OpenNext adapter
(`bun run deploy:cloudflare` in `web/`, which runs `opennextjs-cloudflare build`
and then `deploy`). `bunx wrangler tail` and `wrangler` bindings management
remain valid. `cf` is used for auth, DNS, R2, queues, and account operations.
