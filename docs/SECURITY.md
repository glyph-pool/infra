# Security model

## Zones

| Zone | Members | Exposure |
| --- | --- | --- |
| Edge | `caddy`, `cloudflared` | Public only through Cloudflare or 80/443 in direct mode |
| Application | `pool`, `web` | `backend` + `edge` networks; loopback debug ports |
| Data plane | `postgres`, `redis`, `scorer` | `backend` network only, no default route |
| Observability | `prometheus`, `grafana` | `backend`; loopback ports; Grafana via Access only |
| Signer | external isolated service / KMS | Operator network, never this compose file |

`backend` is a Docker `internal: true` network: containers on it have no
outbound route. Only services that must reach the provider, Glyph API, ACME, or
the internet join `edge`. Redis and Postgres are never published beyond
`BIND_ADDR`.

## Secrets

- `.env` is gitignored and must be `chmod 600`. Production should source values
  from a secret manager or Docker secrets, not a long-lived file on the host.
- No secret is baked into an image or passed as a build arg. The web build arg
  contains only the public API URL.
- Required secrets and rotation expectations:

| Secret | Notes |
| --- | --- |
| `POSTGRES_PASSWORD` | Rotate with a coordinated role password change and pool restart |
| `BETTER_AUTH_SECRET` | 48 random bytes; rotation invalidates sessions, plan a logout |
| `PROVIDER_TOKEN` | Provider API token; least-privilege tenant scope |
| `CLOUDFLARE_TUNNEL_TOKEN` | Tunnel credential; rotate on host or staff changes |
| `R2_ACCESS_KEY_ID` / `R2_SECRET_ACCESS_KEY` | Scoped per workload (pool, backup, releases) |
| `TURNSTILE_SECRET_KEY` | Turnstile server verification |
| `PAYOUT_SIGNER_TOKEN` | Short-lived; never the KMS key itself |
| `METRICS_TOKEN` | Internal scrape bearer token |
| `GRAFANA_ADMIN_PASSWORD` | Change before enabling the profile |

- Never log tokens, cookies, password material, raw auth headers, or provider
  request bodies. The pool logger owns redaction; do not add ad-hoc body logs.
- Do not commit `.env`, `cloudflare/tunnel.yml`, tunnel credentials JSON, `age`
  private keys, R2 tokens, or `backups/`.
- Rotate after any suspected exposure, and prefer dual-token windows so a
  rotation does not require an outage.
- The backup encryption private key is offline and separate from R2
  credentials; compromise of the bucket must not decrypt the ledger.

## Network exposure

- Only Caddy follows `BIND_ADDR` (default `127.0.0.1`). Every other published
  port — web, pool, scorer, Postgres, Redis, Prometheus, Grafana — is
  hard-coded to loopback, so a public edge cannot expose the data plane.
- Direct mode is the only reason to use `BIND_ADDR=0.0.0.0`; then expose only
  80/443 in the host firewall. Never expose 3000/4000/4100/5432/6379/9090/3001.
- Tunnel mode publishes nothing publicly; `cloudflared` is outbound-only.
- Docker publishes ports bypassing some host firewall tools; verify with an
  external port scan after any `BIND_ADDR` change.
- Caddy is the only HTTP entry point. It applies HSTS, nosniff, frame denial,
  referrer policy, a restrictive permissions policy, body limits, and JSON
  access logs. The web app owns its CSP; do not add a conflicting CSP at Caddy
  without testing hydration and third-party assets.
- WebSocket upgrades are allowed by design. Authenticate the handshake, bound
  message size, enforce heartbeats, and rate-limit connection attempts at the
  edge.
- The pool must never contact a Qubic node. Outbound allowlist: the provider
  base URL, `api.glyphq.org`, R2, the scorer, and the signer. Everything else
  can be denied at the host/network policy level.

## Authentication and authorization

- better-auth 1.7.x: username + password, bearer tokens for the TUI, admin
  plugin. Passwords are hashed by the library; never store or log them.
- Username-only signup uses the synthetic address
  `<username>@id.glyph-pool.invalid`. It is not a mailbox and must never be
  used for password reset delivery; reset flows use the authenticated session.
- Cookies: `Secure`, `HttpOnly`, `SameSite=Lax` (or stricter where compatible),
  `COOKIE_DOMAIN=.glyphq.org` in production so web and API share a session.
  Never widen the cookie domain beyond the product zone.
- `BETTER_AUTH_URL` and `WEB_ORIGIN` must be the canonical HTTPS origins; do
  not reflect arbitrary `Origin` headers.
- Turnstile is enforced on sign-up, sign-in, password reset, and other
  credential-changing forms. Verify server-side; fail closed on verification
  errors.
- The TUI stores the `set-auth-token` response in `Bun.secrets`, not in a
  plaintext file or shell history. Tokens are revocable and bound to a session.
- Admin routes require the admin role; do not rely on obscurity. Audit admin
  actions.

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
  credentials.
- Do not put Postgres, Redis, Prometheus, or the scorer behind a Tunnel.
- Verify proxied DNS: grey-cloud records bypass WAF/Turnstile and are not
  supported for production hostnames.

## Data protection

- Ledger and account data are backed up encrypted; see `docs/BACKUP.md`.
- R2 buckets are private. Task artifacts use short-lived signed URLs; releases
  may use a custom domain but never expose backups.
- Collect the minimum identity data needed for mining and payouts. Do not add
  analytics or third-party scripts to authenticated pages without review.
- Postgres listens on the internal network with a password; use TLS to the
  database if it leaves the compose host (managed Postgres requires it).
- Redis is internal and unauthenticated in this compose model. Do not publish
  it; if it must cross hosts, add TLS and `requirepass`/ACL.
- Logs are rotated locally and shipped off-host in production. Apply the same
  redaction rules to shipped logs.

## Supply chain and host

- Images are pinned by tag in the scaffold; pin by digest for production and
  review updates deliberately.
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
