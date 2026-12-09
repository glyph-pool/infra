# Operations runbooks

Every runbook assumes the stack is managed with `docker compose --env-file
.env`. Capture logs and state before restarting anything; the pool persists
assignments and idempotency keys, but in-memory evidence is lost on restart.

Common commands:

```bash
make ps
make logs
docker compose --env-file .env logs --since 30m pool caddy cloudflared
docker compose --env-file .env restart pool
docker compose --env-file .env exec -T postgres psql -U glyph -d glyph_pool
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

## Scorer saturation

**Symptoms**: scorer healthcheck failing, pool scoring timeouts, rising queue
depth/CPU, share verdict latency increasing.

**Impact**: shares must be re-scored before credit. If scoring is unavailable,
the pool fails closed: no credit without a score. Do not disable re-scoring as
a workaround.

**Immediate**

1. Check scorer health and logs; distinguish crash, OOM, and slow scoring.
2. Inspect ANN/task sizes and scoring concurrency. A single oversized artifact
   can starve the queue.
3. Scale the scorer (stateless) and/or raise CPU:

   ```bash
   docker compose --env-file .env -f compose.yaml -f compose.scale.yaml \
     up -d --scale scorer=2
   ```

   Create the override with `ports: !reset []` for pool/scorer first; see
   `docs/DEPLOY.md` §8. Published ports cannot be shared by replicas.
4. Restarting a scorer replica is safe; in-flight shares are retried by the
   pool, subject to `SCORER_TIMEOUT_MS` and idempotency.
5. Keep `SCORER_TIMEOUT_MS` above observed p99 scoring time; raising it without
   fixing saturation only hides the queue.

**Recovery**: healthchecks pass, scoring latency below timeout, queue drains,
no shares accepted without a score.

**After**: benchmark the offending artifact size, review per-replica CPU, and
adjust replica count from measured throughput.

## Payout signer

The signer is isolated. There are no payout keys, seed phrases, or KMS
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

## Database failover

**Symptoms**: pool 5xx, healthcheck failing, Postgres connection errors,
`pg_isready` failing, replication lag or primary loss.

**Immediate**

1. Stop the pool and web to prevent writes during promotion:

   ```bash
   docker compose --env-file .env stop pool web
   ```

2. Confirm the primary is actually down; do not start a second writable primary.
3. Managed Postgres: trigger the provider's failover, then update the database
   host/credentials in the secret store and `.env`. Self-hosted: promote the
   standby using the database's documented procedure.
4. Start Postgres, run `pg_isready`, then apply migrations (forward-only; a
   failover does not skip a migration).
5. Start the pool and verify health, assignment polling, ledger tips, and
   sequences. Restart web last.
6. Confirm the old primary cannot accept writes (fence it) before rejoining.

**Recovery**: pool health, no connection errors, ledger chain continuous,
replication healthy, fresh backup taken.

**After**: record RPO/RTO, data loss window if any, and whether the failover
was automatic. Re-run the restore drill if promotion touched a restored copy.

## Certificate or Tunnel failure

**Direct mode (Caddy ACME)**

**Symptoms**: browser TLS errors, Caddy logs `obtain certificate`, failed
HTTP-01/TLS-ALPN challenge, expired certificate.

1. Verify 80/443/tcp (and 443/udp for HTTP/3) reach the host; ACME cannot
   complete behind a closed firewall.
2. Check DNS points at this host and is not blocked by a proxy during issuance.
3. Confirm Caddy's data volume is intact (`caddy-data`); deleting it forces
   re-issuance and can hit rate limits.
4. Restart Caddy once and watch logs. If issuance is rate-limited, wait for the
   window; do not hammer.
5. As a stopgap, move ingress to Cloudflare Tunnel and switch the site
   addresses to `http://`.

**Tunnel mode**

**Symptoms**: Cloudflare 502/1033, `cloudflared` disconnected, hostname not
resolving, WebSocket refused.

1. `docker compose --env-file .env ps cloudflared caddy` and read
   `cloudflared` logs.
2. Verify `CLOUDFLARE_TUNNEL_TOKEN` is present and not expired/rotated, and
   that the tunnel's public hostnames still point at `http://caddy:80`.
3. Confirm DNS records are proxied CNAMEs to the tunnel, not stale A records.
4. Check Caddy health and the origin directly from the edge network:
   `docker compose exec cloudflared ...` is not available (no shell); use a
   temporary container on the edge network or `caddy` health.
5. Restart `cloudflared`; if it still fails, recreate the tunnel credentials
   and update the token.
6. Cloudflare Access misconfiguration presents as a login loop or 403, not a
   502; check the Access application and service token separately.

**Recovery**: `https://pool.glyphq.org/` returns 200, API health 200, HSTS
present, WebSocket handshake succeeds, certificate expiry is in the future.

**After**: verify Cloudflare WAF/rate-limit rules did not cause the failure;
record the edge status page reference.
