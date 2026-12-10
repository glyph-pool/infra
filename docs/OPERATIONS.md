# Operations runbooks

Every runbook assumes the **local Docker Compose** stack is managed with
`docker compose --env-file .env`, unless it names the production VPS. Production
is a Cloudflare Worker (`pool.glyphq.org`) plus a VPS pool API reached through
the origin-only Tunnel (`api.pool.glyphq.org` → `127.0.0.1:4000`); there is no
Caddy on the VPS. Capture logs and state before restarting anything; the pool
persists assignments and idempotency keys, but in-memory evidence is lost on
restart.

Common commands:

```bash
make validate              # static checks; safe, never contacts production
make ps
make logs
make smoke                 # loopback pool/scorer/web only
docker compose --env-file .env logs --since 30m pool caddy cloudflared
docker compose --env-file .env restart pool
docker compose --env-file .env exec -T postgres \
  sh -c 'psql -U "$POSTGRES_USER" -d "$POSTGRES_DB"'
```

## Provider outage

**Symptoms**: provider HTTP 5xx/timeouts, assignment polling failures, SSE
401/429/5xx, tenant status unavailable, share submissions not returning
verdicts.

**Impact**: no new claims/assignments. Shares may still be submitted but credit
cannot finalise without the authoritative verdict. Never bypass the provider.

**Immediate**

1. Confirm the failure is provider-side: check `PROVIDER_BASE_URL`,
   `PROVIDER_TENANT_ID`, and the provider status endpoint from the host. A 401
   is a credential problem, not an outage.
2. Leave the pool running. It backs off and retries; do not restart in a loop
   and do not raise concurrency.
3. Stop payout batches if verdicts are stale. Keep the signer offline.
4. Watch `pool` logs for the typed error code; distinguish transport,
   auth, rate-limit, and provider-internal errors.
5. If credentials rotated, update `.env` and restart only the pool once.

**Recovery**

- Assignment polling succeeds within one 30s cycle.
- SSE reconnects and resumes from `Last-Event-ID` without a gap.
- Queued share submissions drain; verdicts reconcile.
- No duplicate credits: check idempotency keys and share IDs.

**Never**: point the stack at a Qubic node, replay shares manually, or edit the
ledger to compensate for missing verdicts.

**After**: record outage window, provider incident reference, backlog size, and
whether retries amplified load.

## SSE disconnect

**Symptoms**: `provider_sse` reconnect logs, event IDs repeating or jumping,
stale context/phase, assignment updates delayed while polling still works.

**Immediate**

1. Confirm the disconnect is transport-level (timeouts, 502/504) versus auth
   (401) or rate limit (429).
2. Check the last received event ID and whether the client resumes with
   `Last-Event-ID`. A resume failure often indicates a retained-event window
   or a token issue.
3. If the provider rotated credentials, update `PROVIDER_TOKEN` and restart the
   pool once.
4. Only if reconnect is wedged (no progress after repeated backoff) restart the
   pool. Assignments and idempotency keys are persisted; a reconnect is safe.
5. For a persistent 429, reduce concurrency and let backoff settle; do not
   reconnect faster than `PROVIDER_SSE_RETRY_MS`.

**Recovery**: SSE connected, event IDs advance monotonically, ETag/304 context
refreshes work, phase changes arrive before job pushes.

**After**: compare provider event IDs against pool logs for gaps; verify no
duplicate assignment handling via dedup IDs.

## Miner cannot connect

**Symptoms**: miner shows reconnects, `welcome` never arrives, handshake 401,
TLS failures, or the TUI reports `scorer.unavailable`. Mining state can be
degraded server-side without any WebSocket error.

**Immediate**

1. Confirm the client is supported: releases are **Linux x86_64 and Windows
   x64 only**. There is no macOS or ARM build. Running from a source checkout
   is a development path, not the release installer.
2. Confirm the pool is reachable and not rate-limited:
   `curl -fsS https://api.pool.glyphq.org/readyz` and
   `curl -fsS https://api.pool.glyphq.org/v1/public/status`. `/readyz` covers
   Postgres/migrations/Redis; provider or scorer degradation does not fail it.
3. Check the Rig ID: it is created in the dashboard, stored locally with mode
   `0600`, and can be revoked. A revoked or mistyped rig token fails the
   handshake, not the TLS connection.
4. Confirm the WebSocket path: the miner appends `/gpp/v1` to its configured
   origin (`wss://api.pool.glyphq.org`). A proxy that strips upgrade headers or
   Cloudflare Access in front of the API hostname breaks it; Access belongs only
   on private operator hostnames.
5. Verify version/ABI: the miner needs its matching `libglyph_scorer` (ABI 2)
   beside the binary or via `GLYPH_SCORER_LIB`. Never copy the pool's scorer
   library into a miner; run `glyph-miner --version` and the TUI's library
   diagnostics.
6. If only jobs are missing, the pool is likely `degraded` (no scorer/provider)
   rather than unreachable. Watch `mining.mode` in `/v1/public/status`.

**Recovery**: `welcome` received, heartbeats advance, epoch/job arrives, and a
test share is accepted. The miner never contacts a Qubic node or the provider
directly.

**After**: record miner version, OS/arch, network path (VPN/proxy), and the
pool error code. Do not change pool scoring or provider credentials to fix a
single client.

## Backup job failed

**Symptoms**: the scheduled job reports non-zero, no new object appears in
`postgres/daily/...`, or `backups/last-success` is stale. `make backup` fails
loudly when the stack is down or the dump cannot be verified.

1. Run `make backup` manually and read the first error. A stopped Postgres or a
   full disk is the common cause; fix that before retrying.
2. Verify the new dump with `make backup-verify FILE=...` (it checks the
   `.sha256` sidecar when present).
3. Encrypt and upload before considering the incident closed. Keep the local
   encrypted copy until the object is confirmed.
4. If the failure spans several scheduled runs, take an ad-hoc dump before any
   deploy or migration and escalate the RPO gap in the incident log.
5. Never delete the previous verified backup while the newest one is unproven.

**After**: record the failed window, the last verified backup time, and whether
the scheduler alert fired. Do not rely on Prometheus for this signal: no
backup-freshness metric is exported.

## Scorer saturation

The default API-only VPS model starts no scorer, so `/readyz` stays 200 while
`/v1/public/status` reports `mining.mode: "degraded"` and
`scorer_not_configured`; that is expected and no job is issued. The live host
runs the optional scorer profile (see `docs/VPS.md`), where this runbook
applies. A scorer that is merely old, unpinned, or locally rebuilt is still a
production dependency: record its source commit when it changes.

**Symptoms**: scorer healthcheck failing, pool scoring timeouts, rising queue
depth/CPU, share verdict latency increasing.

**Impact**: shares must be re-scored before credit. If scoring is unavailable,
the pool fails closed: no credit without a score. Do not disable re-scoring as
a workaround.

**Immediate**

1. Check scorer health and logs; distinguish crash, OOM, and slow scoring. Read
   `/healthz` and `/readyz` separately: the container healthcheck is liveness.
2. Inspect ANN/task sizes and scoring concurrency. A single oversized artifact
   can starve the queue.
3. Scale the scorer (stateless) and/or raise CPU:

   ```bash
   docker compose --env-file .env -f compose.yaml -f compose.scale.yaml \
     up -d --scale scorer=2
   ```

   The committed `compose.scale.yaml` clears the loopback debug ports for
   `pool` and `scorer`; see `docs/DEPLOY.md` §8. Published ports cannot be
   shared by replicas. Never use it on the VPS, which needs `127.0.0.1:4000`.
4. Restarting a scorer replica is safe; in-flight shares are retried by the
   pool, subject to `SCORER_TIMEOUT_MS` and idempotency. On the VPS, restart it
   only through the optional profile:
   `docker compose -f compose.yaml -f compose.vps.yaml --profile scorer --env-file .env restart scorer`.
5. Keep `SCORER_TIMEOUT_MS` above observed p99 scoring time; raising it without
   fixing saturation only hides the queue.
6. The pool's default `SCORER_TIMEOUT_MS` (20 s) is shorter than the scorer's
   default 30 s deadline. On timeout the pool retries; the scorer may still be
   finishing the abandoned request. Lower `SCORER_DEADLINE_MS` below the pool
   timeout if wasted work matters more than a generous server budget.

**Recovery**: healthchecks pass, scoring latency below timeout, queue drains,
no shares accepted without a score.

**After**: benchmark the offending artifact size, review per-replica CPU, and
adjust replica count from measured throughput.

## Payout signer

The signer is **not implemented**. These steps apply only after an isolated
signer exists; until then `PAYOUT_SIGNER_*` stays empty and payouts are
operator-recorded. The signer is isolated. There are no payout keys, seed phrases, or KMS
credentials in compose, `.env`, or the pool image. If it is unavailable,
payouts stop; that is the correct failure mode.

**Symptoms**: signer health/5xx/timeout, KMS access denied, payout batch stuck,
signer token rejected.

**Immediate**

1. Stop dequeueing new payout batches. Do not fall back to an in-process key or
   a locally generated key.
2. Check signer health, KMS key state/rotation, network policy, and token
   expiry.
3. Verify the ledger and provider balances for any batch whose status is
   ambiguous. A signer timeout does not mean the transaction was not signed.
4. Rotate the signer token using a dual-token window (new token accepted,
   deploy, revoke old). Never email or log tokens.
5. If compromise is suspected: halt payouts, disable the KMS key or signing
   policy, preserve signer audit logs, rotate all tokens, and reconcile every
   transaction since the last known-good audit point.

**Recovery**: signer healthy, token rotated, pending batches reconciled, and a
manual approval for the first batch after the incident.

**After**: verify no key material was copied into a container, image layer, or
backup. Review who can invoke the signer.

## Ledger integrity failure

**Symptoms**: `GET /v1/admin/accounting/integrity` returns `409`, or the
`unbalanced` array or `duplicateKeys` count is non-zero.

1. Stop new credits and payout approvals. Do not edit ledger rows by hand.
2. Capture the integrity response, the affected transaction IDs, pool logs, and
   a fresh Postgres dump before changing anything.
3. Identify whether the imbalance came from a deployment, a restore, or a
   concurrent write. Compare against the last known-good backup and audit log
   (`GET /v1/admin/accounting/audit`).
4. Restore the verified backup if the live database cannot be reconciled; follow
   the restore drill in `docs/BACKUP.md`.
5. Reconcile provider balances before resuming credits, then resume payouts only
   after a manual approval.

**Never** run `UPDATE`/`DELETE` on ledger tables to make the check pass.

## Database failover

**Symptoms**: pool 5xx, healthcheck failing, Postgres connection errors,
`pg_isready` failing, replication lag or primary loss.

**Immediate**

1. Stop the pool to prevent writes during promotion. There is no web container
   on the VPS (the web is a Worker):

   ```bash
   docker compose -f compose.yaml -f compose.vps.yaml --env-file .env stop pool
   ```

   Local compose also stops `web`: `docker compose --env-file .env stop pool web`.

2. Confirm the primary is actually down; do not start a second writable primary.
3. Managed Postgres: trigger the provider's failover, then update the database
   host/credentials in the secret store and `.env`. Self-hosted: promote the
   standby using the database's documented procedure.
4. Start Postgres, run `pg_isready`, then apply migrations (forward-only; a
   failover does not skip a migration).
5. Start the pool and verify health, assignment polling, ledger tips, and
   sequences. The web is a Worker in production, so there is nothing to restart
   here; local compose may restart `web` last.
6. Confirm the old primary cannot accept writes (fence it) before rejoining.

**Recovery**: pool health, no connection errors, ledger chain continuous,
replication healthy, fresh backup taken.

**After**: record RPO/RTO, data loss window if any, and whether the failover
was automatic. Re-run the restore drill if promotion touched a restored copy.

## Certificate or Tunnel failure

### Production origin Tunnel (API)

**Symptoms**: Cloudflare 502/1033 on `api.pool.glyphq.org`, Worker
`/api/*` returning 502, `cloudflared` disconnected, hostname not resolving,
WebSocket refused.

1. On the VPS, check the `cloudflared` systemd service and its logs; confirm the
   Tunnel token is present, current, and scoped to the API tunnel.
2. Confirm ingress is still `api.pool.glyphq.org` → `http://127.0.0.1:4000` and
   that no web/pool hostname was added to it.
3. Confirm DNS is a proxied CNAME to `<tunnel-id>.cfargotunnel.com`, not a stale
   A/AAAA record.
4. Verify the pool locally: `curl -fsS http://127.0.0.1:4000/readyz`,
   `curl -fsS http://127.0.0.1:4000/healthz`, and
   `curl -fsS http://127.0.0.1:4000/v1/public/status`. Check container health,
   Postgres, and Redis as above.
5. Restart `cloudflared` once; if it still fails, recreate the tunnel
   credentials and update the token on the host.
6. Cloudflare Access misconfiguration affects only the private operator
   hostnames; it presents as a login loop or 403, not a 502. The API hostname is
   intentionally reachable by miner/TUI clients, so do not add Access to it.

**Recovery**: `https://api.pool.glyphq.org/readyz`,
`https://api.pool.glyphq.org/healthz`, and
`https://pool.glyphq.org/api/auth/get-session` return 200, WebSocket handshake succeeds,
and no origin port is publicly reachable.

### Local compose tunnel (developer stack)

This tunnel fronts local Caddy and is not the production path.

1. `docker compose --env-file .env ps cloudflared caddy` and read
   `cloudflared` logs.
2. Verify `CLOUDFLARE_TUNNEL_TOKEN` is present and not expired/rotated, and
   that the dev tunnel's ingress still points at `http://caddy:80`.
3. Confirm the dev DNS records are proxied CNAMEs to the dev tunnel, not stale
   A records.
4. Check Caddy health and the origin from the edge network; the cloudflared
   image has no shell, so use a temporary container or Caddy health.
5. Restart `cloudflared`; if it still fails, recreate the tunnel credentials
   and update the token.

### Local direct TLS (Caddy ACME, developer stack)

**Symptoms**: browser TLS errors, Caddy logs `obtain certificate`, failed
HTTP-01/TLS-ALPN challenge, expired certificate.

1. Verify 80/443/tcp (and 443/udp for HTTP/3) reach the local host; ACME cannot
   complete behind a closed firewall.
2. Check DNS points at this host and is not blocked by a proxy during issuance.
3. Confirm Caddy's data volume is intact (`caddy-data`); deleting it forces
   re-issuance and can hit rate limits.
4. Restart Caddy once and watch logs. If issuance is rate-limited, wait for the
   window; do not hammer.
5. As a stopgap, use the local compose tunnel profile with `http://` site
   addresses, or stop Caddy and use the origin tunnel from `docs/VPS.md`.

**After**: verify Cloudflare WAF/rate-limit rules did not cause the failure;
record the edge status page reference. Confirm no web hostname was added to the
production Tunnel.
