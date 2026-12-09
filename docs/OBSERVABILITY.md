# Observability

Three signal classes, deliberately minimal at scaffold stage:

| Signal | Source | Collection |
| --- | --- | --- |
| Metrics | pool `/metrics`, scorer `/metrics` (documented targets; neither endpoint is implemented yet) | Prometheus (compose profile `observability`) |
| Traces | pool OTel SDK; scorer OTLP when enabled | External OTLP endpoint, not provisioned here |
| Logs | all containers to stdout/stderr | Docker `json-file` with rotation; ship off-host in production |

No alert rules, thresholds, or fabricated SLO numbers ship with this scaffold.
They must be derived from a measured baseline and the product's error budget.

## Metrics

Prometheus config: [`../prometheus/prometheus.yml`](../prometheus/prometheus.yml).

- `pool:4000/metrics` — target: API, provider lifecycle, assignments, SSE
  reconnects, WebSocket sessions, share verdicts, ledger, Postgres/Redis pool
  health. Not implemented yet.
- `scorer:4100/metrics` — target: scoring latency, throughput, queue depth,
  errors. Not implemented yet.
- Prometheus self-scrape.

When implemented, the pool's metrics endpoint will require
`Authorization: Bearer $METRICS_TOKEN` when `METRICS_TOKEN` is set. Prometheus
does not expand environment variables; provision the token as a file and
uncomment the `authorization` block, or keep the endpoint unreachable outside
the backend network. Never put the token in `prometheus.yml` committed to git.

Start the profile:

```bash
docker compose --env-file .env --profile observability up -d
```

Prometheus: <http://127.0.0.1:9090>
Grafana: <http://127.0.0.1:3001>

Both bind to loopback. In production, publish Grafana only through Cloudflare
Access; never expose Prometheus.

Metric naming convention: lowercase snake_case with a stable subsystem prefix
(`pool_`, `scorer_`, `provider_`, `ws_`, `ledger_`). Units in the name
(`_seconds`, `_bytes`, `_total`). Do not create a second convention.

### What to watch first

- **Provider lifecycle**: claim/release errors, assignment poll latency, SSE
  disconnects and resume failures, tenant status.
- **Share pipeline**: submissions accepted/rejected, re-score latency, scorer
  timeouts, deduplicated idempotency keys, verdict authority.
- **Ledger**: credit writes, balance reconciliation drift, duplicate share IDs.
- **Sessions**: active WebSocket connections, handshake failures, resume
  success, hashrate report freshness.
- **Saturation**: scorer queue depth/CPU, pool event-loop lag, Postgres
  connections and slow queries, Redis memory and evictions.
- **Edge**: Cloudflare Worker/API Tunnel 4xx/5xx, WAF and rate-limit hits,
  Worker proxy failures. Local Caddy request and body-rejection metrics are
  developer-stack only.

Do not add alerts for metrics before the metric exists and has a baseline.

## Traces

The pool reads standard OTel environment variables:

```dotenv
OTEL_SERVICE_NAME=glyph-pool
OTEL_EXPORTER_OTLP_ENDPOINT=
OTEL_SDK_DISABLED=true
```

There is no collector in this compose file. When an OTLP endpoint (collector,
vendor, or self-hosted Tempo/Jaeger) is available, set the endpoint and
`OTEL_SDK_DISABLED=false` in `.env`. The pool and scorer are separate services:
give them distinct service names and propagate trace context across the HTTP
scoring call and provider requests.

Trace the request boundaries that matter: HTTP API request, share submit and
re-score, provider call, ledger write. Do not trace every internal function.

## Logs

All services log to stdout/stderr. Compose applies a `json-file` rotation of
10 MB × 3 per container. That is a local safety net, not a retention policy.

In production, ship logs off-host (Loki, OpenSearch, or Cloudflare Logpush for
edge requests). Required fields for pool logs:

- timestamp (UTC, RFC 3339), level, service, version
- request/connection ID; session ID for WebSocket; share ID and idempotency key
- provider request ID/tenant where applicable
- error code from the typed error taxonomy

Never log tokens, cookies, password material, full provider payloads, or wallet
addresses tied to payout signing. Redaction is enforced in the pool logger; do
not add raw body logging.

Caddy access logs are JSON on stdout, one line per request, in the local
compose stack only. Keep the client IP handling in mind behind Cloudflare: in
the local tunnel profile Caddy sees `CF-Connecting-IP` and `X-Forwarded-For`
from `cloudflared`. Only trust those headers from the edge network. Production
request logs come from Cloudflare (Worker observability/Logpush) and the VPS
pool, not Caddy.

## Grafana

Provisioning is file-based:

- datasource: `grafana/provisioning/datasources/datasource.yml` → Prometheus
- dashboard provider: `grafana/provisioning/dashboards/dashboards.yml`
- dashboards directory: `grafana/dashboards/` (empty at scaffold stage)

Dashboard intent (build after metrics exist):

1. **Provider health** — request rate/errors/latency, SSE reconnect state,
   assignment poll freshness, tenant status.
2. **Share pipeline** — submissions, re-score latency, verdict mix, dedupe,
   scorer saturation.
3. **Ledger and balances** — credit rate, reconciliation drift, payout queue
   (no balance values in dashboards).
4. **API and sessions** — request rate/latency/errors, active WebSockets,
   handshake/resume failures, hashrate freshness.
5. **Data layer** — Postgres connections/locks/slow queries, Redis memory,
   evictions, persistence errors.
6. **Edge** — Cloudflare Worker/Tunnel request and error rates (local Caddy
   only in the developer stack).

Keep dashboards read-only in Grafana (`allowUiUpdates: false`); commit JSON
exports to `grafana/dashboards/` instead of editing in the UI.

## SLOs

Define SLOs after running a baseline. Candidate SLIs only:

- availability and p95 latency for authenticated API requests;
- share acceptance → verdict latency;
- provider lifecycle success rate (claims, releases, submits);
- WebSocket session establishment and 24h retention;
- backup freshness (last successful encrypted dump age).

No numeric objectives are set here. Once chosen, record them in this file and
derive alert thresholds from the error budget — not from arbitrary numbers.

## Access and retention

- Grafana admin credentials come from `.env` (`GRAFANA_ADMIN_PASSWORD`);
  change the default before enabling the profile.
- Grafana and Prometheus bind to `127.0.0.1` by default. For remote access, use
  Cloudflare Access, not a public port.
- Prometheus retention defaults to `15d` (`PROMETHEUS_RETENTION`); size disk
  accordingly. Extend only with a plan for downsampling or remote write.
- Log retention off-host must match the incident-response policy; local Docker
  logs are capped and disappear with the container.
