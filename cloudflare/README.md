# Cloudflare setup

The public origin is `pool.glyphq.org`, exposed through a remotely managed Cloudflare Tunnel. The host
runs only the `cloudflared` connector; no inbound web ports are opened.

## Tunnel

Create a remotely managed tunnel in the Cloudflare account that owns `glyphq.org`:

```bash
cf tunnels create --name abysspool-prod --config-source cloudflare
```

Set the ingress with the tunnel ID. `caddy` is the Compose service name, resolved by the connector:

```bash
cf tunnels config update <tunnel-id> --body '{"config":{"ingress":[
  {"hostname":"pool.glyphq.org","service":"http://caddy:8080"},
  {"service":"http_status:404"}
]}}'
```

Store the connector token in `/opt/abysspool/.env`:

```bash
cf tunnels token get <tunnel-id>
# paste as CLOUDFLARE_TUNNEL_TOKEN=... on the server, then
# chmod 600 /opt/abysspool/.env
```

The Compose `cloudflared` service reads the token and connects outbound.

## DNS

Replace the stale A record at `pool` with a proxied CNAME to `<tunnel-id>.cfargotunnel.com`. Keep the
record proxied. Do not create an A record pointing at the host; that would bypass the tunnel and fail
because the firewall does not allow 80/443.

## TLS

Cloudflare terminates TLS at the edge. The tunnel origin is HTTP inside the Docker network; do not
publish Caddy on the host.

## Verification

```bash
dig +short pool.glyphq.org
curl -sS -o /dev/null -w '%{http_code}\n' https://pool.glyphq.org/health
curl -sS https://pool.glyphq.org/api/v1/pool/summary
```

A 502 from Cloudflare means the tunnel is connected but Caddy is not healthy. A 530 means the tunnel
DNS route is missing or the connector is not running.
