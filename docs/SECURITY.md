# Security model

## Zones

This table describes the **local Docker Compose** stack. Production is a
Cloudflare Worker at `pool.glyphq.org` plus an origin-only Cloudflare Tunnel to
the VPS API at `127.0.0.1:4000`; Caddy is not deployed there.

| Zone | Members | Exposure |
| --- | --- | --- |
| Edge (local) | `caddy`, `cloudflared` | Loopback or Cloudflare; developer stack only |
| Application | `pool`, `web` | `backend` + `edge` networks; loopback debug ports |
| Data plane | `postgres`, `redis`, `scorer` | `backend` network only, no default route |
| Observability (overlay) | `prometheus`, `grafana` | `backend`; loopback ports; Grafana via Access only |
| Signer | not implemented; future isolated service / KMS | Operator network, never this compose file |

The base compose file defaults to `NODE_ENV=development` for local plain-HTTP
auth; staging sets `production`, and the VPS overlay always forces it. Never
deploy the localhost example origins to a shared environment.

`backend` is a Docker `internal: true` network: containers on it have no
outbound route. Only services that must reach the provider, Glyph API, ACME, or
the internet join `edge`. Redis and Postgres are never published beyond
`BIND_ADDR`.

## Secrets

- `.env` is gitignored and must be `chmod 600`. Production should source values
  from a secret manager or Docker secrets, not a long-lived file on the host.
- No secret is baked into an image or passed as a build arg. The only web build
  argument is the public Turnstile site key (`NEXT_PUBLIC_TURNSTILE_SITE_KEY`).
- Required secrets and rotation expectations:

| Secret | Notes |
| --- | --- |
| `POSTGRES_PASSWORD` | Rotate with a coordinated role password change and pool restart |
| `BETTER_AUTH_SECRET` | 48 random bytes; rotation invalidates sessions, plan a logout |
| `PROVIDER_TOKEN` | Provider API token; least-privilege tenant scope |
| `CLOUDFLARE_TUNNEL_TOKEN` | Tunnel credential; rotate on host or staff changes |
| `R2_ACCESS_KEY_ID` / `R2_SECRET_ACCESS_KEY` | Reserved; scoped per workload when R2 is enabled |
| `TURNSTILE_SECRET_KEY` / `TURNSTILE_SITE_KEY` | Coherent Turnstile pair; required in production unless `TURNSTILE_OPT_OUT=true` |
| `PAYOUT_SIGNER_TOKEN` | Reserved; signer not implemented. Short-lived when added; never the KMS key |
| `METRICS_TOKEN` | Internal scrape bearer token |
| `GRAFANA_ADMIN_PASSWORD` | Required before enabling the observability overlay |

- Never log tokens, cookies, password material, raw auth headers, or provider
  request bodies. The pool logger owns redaction; do not add ad-hoc body logs.
- Do not commit `.env`, `cloudflare/tunnel.yml`, tunnel credentials JSON, `age`
  private keys, R2 tokens, or `backups/`.
- Rotate after any suspected exposure, and prefer dual-token windows so a
  rotation does not require an outage.
- The backup encryption private key is offline and separate from R2
  credentials; compromise of the bucket must not decrypt the ledger.

## Network exposure

- Only Caddy follows `BIND_ADDR` (default `127.0.0.1`) in the local compose
  stack. Every other published port — web, pool, scorer, Postgres, Redis,
  Prometheus, Grafana — is hard-coded to loopback, so a local edge cannot
  expose the data plane.
- Production has no Caddy and no public VPS HTTP port. The web is a Worker; the
  API is reachable only through the Cloudflare Tunnel from `127.0.0.1:4000`.
- Never expose 3000/4000/4100/5432/6379/9090/3001 on the VPS or the internet.
- `cloudflared` is outbound-only. Verify no inbound firewall rule forwards the
  pool or data-plane ports.
- Docker publishes ports bypassing some host firewall tools; verify with an
  external port scan after any `BIND_ADDR` change.
- In the local stack, Caddy is the only HTTP entry point. It applies HSTS,
  nosniff, frame denial, referrer policy, a restrictive permissions policy,
  body limits, and JSON access logs. Production edge policy (TLS, WAF, headers)
  lives at Cloudflare and in the Worker; the web app owns its CSP, so do not add
  a conflicting CSP at Caddy without testing hydration and third-party assets.
- WebSocket upgrades are allowed by design. Authenticate the handshake, bound
  message size, enforce heartbeats, and rate-limit connection attempts at the
  edge.
- The pool must never contact a Qubic node. Outbound allowlist: the provider
  base URL, `api.glyphq.org`, R2, the scorer, and the signer. Everything else
  can be denied at the host/network policy level.

## Authentication and authorization

- better-auth 1.7.x: username + password and the admin plugin. Passwords are
  hashed by the library; never store or log them.
- Browser auth is same-origin through the Worker's `/api/*` proxy. The pool
  never issues a browser bearer session token; `set-auth-token` is absent,
  removed from CORS exposure, and stripped by the proxy.
- Username-only signup uses the server-derived synthetic address
  `<username>@id.glyph-pool.invalid`. The client email payload is ignored. It is
  not a mailbox and must never be used for password reset delivery.
- Usernames are immutable, including through admin update endpoints.
- Cookies: `Secure`, `HttpOnly`, `SameSite=Lax`. The session cookie is host-only
  for `pool.glyphq.org` by default; keep `COOKIE_DOMAIN` empty. If deliberately
  shared with the API host, production accepts only `.pool.glyphq.org`. Never
  use `.glyphq.org`; that leaks the session to unrelated subdomains.
- `BETTER_AUTH_URL` and `WEB_ORIGIN` must be the same canonical HTTPS web
  origin; do not reflect arbitrary `Origin` headers.
- Turnstile is enforced on sign-up only. The site key and secret are a coherent
  pair in production unless `TURNSTILE_OPT_OUT=true` is explicitly documented.
  Verify server-side; fail closed on verification errors.
- Auth rate limiting uses shared Redis storage and fails closed when Redis is
  unavailable. Trust only `cf-connecting-ip` unless `TRUSTED_PROXY_CIDRS`
  names another proxy that appends `X-Forwarded-For`.
- Admin bootstrap is configuration by immutable better-auth user ID
  (`ADMIN_USER_IDS`), never by username. Usernames and signups cannot claim the
  role. Admin routes require the admin role; audit admin actions.

## Payout signer isolation

- Signing keys live in KMS/HSM or an isolated signer host. The pool holds only
  a short-lived token and calls the signer over an authenticated channel.
- No payout key, seed phrase, KMS credential, or signing certificate belongs in
  `compose.yaml`, `.env`, an image, a log, or a backup.
- The signer is not on the `edge` or `backend` network. Restrict it to the pool
  host/service identity; default-deny everything else.
- Payout batches require idempotency and reconciliation with the provider.
  A signer timeout is ambiguous: check state before retrying.
- On suspected compromise: halt payouts, disable the signing key, preserve
  audit logs, rotate tokens, and reconcile all transactions since the last
  known-good point.

## Cloudflare and edge

- Cloudflare Access protects Grafana and any admin surface; only the public
  product hostnames are reachable without Access.
- WAF managed/OWASP rulesets plus rate limits on auth and mutating routes.
  Deploy in log mode first and measure before enforcing.
- Turnstile and rate limits are not a substitute for authentication or
  server-side authorization.
- Keep the Tunnel token scoped to one tunnel; delete unused tunnels and
  credentials. The production Tunnel carries the API hostname and private
  operator hostnames only, never the web hostname.
- Do not put Postgres, Redis, or Prometheus behind a Tunnel. The scorer has no application
  authentication; do not expose it through a public Tunnel or Access hostname. Reach it only on the
  private Compose network or a private VPS interface until an authenticated egress design exists.
- Turnstile site and secret keys are a pair from one widget; store the secret
  only in the pool environment and rotate both values together.
- Verify proxied DNS: grey-cloud records bypass WAF/Turnstile and are not
  supported for production hostnames.

## Data protection

- Ledger and account data are backed up encrypted; see `docs/BACKUP.md`.
- R2 buckets are private. The current pool serves task artifacts from Postgres through
  `GET /v1/tasks/:sha256`; R2 artifact delivery with signed URLs is a target. Releases may use a
  custom domain but never expose backups.
- Collect the minimum identity data needed for mining and payouts. Do not add
  analytics or third-party scripts to authenticated pages without review.
- Postgres listens on the internal network with a password; use TLS to the
  database if it leaves the compose host (managed Postgres requires it).
- Redis is internal and unauthenticated in this compose model. Do not publish
  it; if it must cross hosts, add TLS and `requirepass`/ACL.
- Logs are rotated locally and shipped off-host in production. Apply the same
  redaction rules to shipped logs.

## Supply chain and host

- Compose examples use image tags; production must pin by digest and review updates deliberately.
- Pool/scorer/web images run as non-root where their Dockerfiles allow. Do not
  add `privileged`, host networking, or the Docker socket to any service.
- Scan images and dependencies in CI; keep Biome/TypeScript/compiler checks and
  `bun audit`/equivalent in the repos' pipelines.
- Keep the host patched, time-synced (auth and provider signatures depend on
  it), and reachable only on SSH from a management network. Disable password
  SSH; use keys or hardware-backed credentials.
- Restrict access to Docker (membership in the `docker` group is root
  equivalent). Do not run unrelated workloads on the pool host.
- Monitor disk, certificate expiry, backup freshness, and failed auth spikes.

## Incident response

1. Preserve evidence: logs, container state, provider reports, ledger tips.
2. Contain: remove public ingress, stop payouts, revoke the affected token or
   tunnel credential.
3. Eradicate: rotate secrets, patch images, rebuild from a clean checkout.
4. Recover: restore from a verified backup if needed, reconcile with the
   provider, then re-enable traffic and payouts gradually.
5. Record timeline, blast radius, and follow-ups; rotate every secret that
   could have been exposed.
