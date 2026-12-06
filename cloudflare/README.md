# Cloudflare setup

The public origin is `pool.glyphq.org`, exposed through a remotely managed Cloudflare Tunnel. The
operator console at `ops.pool.glyphq.org` shares the same tunnel and Caddy listener. The host runs
only the `cloudflared` connector; no inbound web ports are opened.

## Tunnel

Create a remotely managed tunnel in the Cloudflare account that owns `glyphq.org`:

```bash
cf tunnels create --name glyph-pool-prod --config-source cloudflare
```

Set the ingress with the tunnel ID. `caddy` is the Compose service name, resolved by the connector.
Both hostnames point at `caddy:8080`; Caddy selects the `ops` host route by `Host` header:

```bash
cf tunnels config update <tunnel-id> --body '{"config":{"ingress":[
  {"hostname":"pool.glyphq.org","service":"http://caddy:8080"},
  {"hostname":"ops.pool.glyphq.org","service":"http://caddy:8080"},
  {"service":"http_status:404"}
]}}'
```

Never add the internal `caddy:9090` metrics/status listener to an ingress, and never point an
ingress directly at `web:3000` or any other service port.

Store the connector token in `/opt/glyph-pool/.env`:

```bash
cf tunnels token get <tunnel-id>
# paste as CLOUDFLARE_TUNNEL_TOKEN=... on the server, then
# chmod 600 /opt/glyph-pool/.env
```

The Compose `cloudflared` service reads the token and connects outbound.

## DNS

Delete the stale A record and create proxied CNAMEs to `<tunnel-id>.cfargotunnel.com` for both
hostnames:

```bash
cf -z glyphq.org dns records delete <record-id> --force
cf -z glyphq.org dns records create --body '{"type":"CNAME","name":"pool.glyphq.org","content":"<tunnel-id>.cfargotunnel.com","proxied":true,"ttl":1}'
cf -z glyphq.org dns records create --body '{"type":"CNAME","name":"ops.pool.glyphq.org","content":"<tunnel-id>.cfargotunnel.com","proxied":true,"ttl":1}'
```

Do not create A records pointing at the host; that would bypass the tunnel and fail because the
firewall does not allow 80/443.

The operator console is private by application policy: `OPS_ALLOWED_USERS` must be set on the server
before the `ops.pool.glyphq.org` DNS record is created, and `BETTER_AUTH_TRUSTED_ORIGINS` must list
both `https://pool.glyphq.org` and `https://ops.pool.glyphq.org`. The Next.js app returns 404/403 to
unauthenticated or non-allowlisted sessions. Optionally add a Cloudflare Access application for
`ops.pool.glyphq.org` as an edge-level second factor; Access is configured in the Cloudflare
dashboard, not in this repository.

## TLS

Cloudflare terminates TLS at the edge. The tunnel origin is HTTP inside the Docker network; do not
publish Caddy on the host.

## Verification

```bash
dig +short pool.glyphq.org
curl -sS -o /dev/null -w '%{http_code}\n' https://pool.glyphq.org/health
curl -sS https://pool.glyphq.org/api/v1/pool/summary
```

For the operator console, an unauthenticated request must not return operator data:

```bash
dig +short ops.pool.glyphq.org
curl -sS -o /dev/null -w '%{http_code}\n' https://ops.pool.glyphq.org/
# expect 404 or 403 without an allowlisted BetterAuth session
```

A 502 from Cloudflare means the tunnel is connected but Caddy is not healthy. A 530 means the tunnel
DNS route is missing or the connector is not running.
