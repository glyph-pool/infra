# Observability

Three signal classes, deliberately minimal:

| Signal | Source | Collection |
| --- | --- | --- |
| Metrics | pool `/metrics` (bearer-token protected) and scorer `/metrics` | Prometheus (observability overlay) |
| Traces | none wired in the pool; scorer has no OTel exporter | External OTLP endpoint, not provisioned here |
| Logs | all containers to stdout/stderr | Docker `json-file` with rotation; ship off-host in production |

No alert rules, thresholds, or fabricated SLO numbers ship with this stack.
They must be derived from a measured baseline and the product's error budget.

## Metrics

Prometheus config: [`../prometheus/prometheus.yml`](../prometheus/prometheus.yml).

- `pool:4000/metrics` — implemented: build/process gauges, HTTP request counter
  and latency histogram by matched route, readiness gauges, mining runtime and
  current-epoch job/share/identity gauges, provider assignment/SSE state,
  WebSocket session/pending-share/backpressure counters, and ledger/payout
  gauges. Still missing: a scorer HTTP client family, Postgres/Redis exporter
  metrics, and backup freshness.
- `scorer:4100/metrics` — implemented: request counts/durations by endpoint,
  error codes, batch size, queue depth, in-flight requests, random-pool
  derivations, and build/backend info.
- Prometheus self-scrape.

The pool requires `Authorization: Bearer $METRICS_TOKEN` and returns `404` when
the token is unset or wrong. Prometheus does not expand environment variables,
so the observability overlay writes the same value from the environment to a
container-local `/tmp/metrics-token` file before Prometheus starts. The token
never appears in the committed scrape config.

Start the overlay (set `GRAFANA_ADMIN_PASSWORD` and, to scrape the pool,
`METRICS_TOKEN`):

```bash
make obs-up
# equivalent: docker compose --env-file .env \
#   -f compose.yaml -f compose.observability.yaml up -d prometheus grafana

make validate   # promtool + Caddy + compose checks; pulls no application images
```

The overlay's own healthchecks probe `/-/healthy` (Prometheus) and
`/api/health` (Grafana). Neither stack needs the application containers to be
running for `make validate`, so the check is safe on a workstation with no
stack.

Prometheus: <http://127.0.0.1:9090>
Grafana: <http://127.0.0.1:3001>

Both bind to loopback. In production, publish Grafana only through Cloudflare
Access; never expose Prometheus. The overlay defaults to pinned
`prom/prometheus:v3.16.0` and `grafana/grafana:13.4.0`; production should pin
both by digest via `PROMETHEUS_IMAGE` / `GRAFANA_IMAGE`. Do not use floating
tags on a host you expect to reproduce.

The scorer job is only valid where a scorer runs. On the API-only VPS model the
scorer target is down until the optional `scorer` profile is started; that is
expected, not a Prometheus fault. Do not page on `up{job="scorer"}` there until
a scorer is provisioned. Prometheus and Grafana can run on the API host with
`-f compose.observability.yaml`; they join the private `backend` network and
publish no public port.

Metric naming convention: lowercase snake_case with a stable service prefix.
The pool uses `glyph_pool_` (`glyph_pool_http_requests_total`,
`glyph_pool_ready`, `glyph_pool_mining_*`) and the scorer uses `scorer_`.
Units in the name (`_seconds`, `_bytes`, `_total`). Do not create a second
convention.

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
  developer-stack only. `cloudflared` exposes `/metrics` on its own listener,
  but this Prometheus config does not scrape it: in production the metrics port
  is bound to `127.0.0.1` on the host, not on the `backend` network. Use
  Cloudflare analytics plus a host-level scrape/tunnel-health check; do not
  open the tunnel metrics port to a shared network.

Do not add alerts for metrics before the metric exists and has a baseline.

## Traces

The pool declares `@opentelemetry/api` but does **not** wire an SDK or exporter, and the scorer
has no OTel path. `.env.example` reserves:

```dotenv
OTEL_SERVICE_NAME=glyph-pool
OTEL_EXPORTER_OTLP_ENDPOINT=
OTEL_SDK_DISABLED=true
```

These variables are not consumed by the current pool runtime. There is no collector in this
compose file either; do not assume traces exist until the SDK is implemented. When it is, trace
the request boundaries that matter: HTTP API request, share submit and re-score, provider call,
ledger write.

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
addresses tied to payout signing. The pool has no redacting logger yet; redaction is a code-review
requirement, so do not add raw body logging.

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
- dashboards directory: `grafana/dashboards/` (empty; no dashboard JSON shipped)

Dashboard intent (build against measured series; the pool/scorer metrics above now exist):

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

- Grafana admin credentials come from `.env` (`GRAFANA_ADMIN_PASSWORD`); the
  overlay refuses to start without one. Set `GRAFANA_ROOT_URL` to the public
  Access hostname (for example `https://grafana.pool.internal`) when Grafana is
  reached through the Tunnel.
- The mounted Prometheus/Grafana config must be readable by the container users
  (mode `0644` is sufficient). A `0600` checkout mounts an unreadable config and
  the container exits.
- Grafana and Prometheus bind to `127.0.0.1` by default. For remote access, use
  Cloudflare Access, not a public port.
- Prometheus retention defaults to `15d` (`PROMETHEUS_RETENTION`); size disk
  accordingly. Extend only with a plan for downsampling or remote write.
- Log retention off-host must match the incident-response policy; local Docker
  logs are capped and disappear with the container.
