# Backup and restore

Postgres holds the authoritative ledger (shares, verdicts, credit, balances,
sessions, rigs, provider leases and the submission journal). Redis holds only
reconstructible auth rate-limit windows today; it is not a source of truth and
is not backed up. Task artifacts are also in Postgres in the current runtime.
Release artifacts are published from GitHub Releases today; the R2
`glyph-pool-releases` bucket is reserved for a future mirror. R2 stores encrypted
database dumps when the backup job is configured to upload them.

Backups are logical `pg_dump` custom-format archives. That keeps restores
portable across Postgres 17 minor upgrades and lets a dump be verified without
starting the stack. For minute-level RPO, add WAL archiving (pgBackRest or a
managed Postgres offering) later; this stack targets a daily RPO.

## What is backed up

| Data | Location | Method |
| --- | --- | --- |
| Ledger, accounts, assignments, verdicts, balances | Postgres | `pg_dump -Fc`, encrypted |
| Auth rate-limit windows | Redis | Not backed up; rebuilds |
| Task artifacts | Postgres now; R2 target | Included in the Postgres dump today |
| Release artifacts | GitHub Releases now; R2 bucket reserved | Re-download from the release tag; verify `SHA256SUMS` |
| Release pins and rollback env | `/opt/glyph-pool/releases/`, `.env.release` | Copy to the operator secret store; not in a database dump |
| Compose env and configuration | Operator secret store | Not in git |
| Prometheus time series, Grafana internal state | Docker volumes | Not backed up; metrics are disposable, dashboards live in git |

Never copy `.env` into a backup bucket. Provider tokens, the auth secret, and
R2 credentials are recoverable from the secret store, not from a database
dump. The `.env.release` and dated rollback files are small and non-secret
(digests only), but they are required to reproduce a rollback: copy them with
the release notes.

## Taking a backup

```bash
cd infra
make backup
ls -lh backups/
```

The target runs `pg_dump -Fc` inside the Postgres container and writes
`backups/glyph-pool-<UTC timestamp>.dump`, a `.toc` from `pg_restore --list`,
and a `.sha256` sidecar. The target sets `umask 077`, so the dump and its
sidecars are `0600`; do not loosen that. It aborts and deletes a partial or
unverifiable dump. It does not need the pool to be stopped: `pg_dump` takes a
consistent snapshot. Large databases can take minutes; do not run it during a
migration.

On the VPS the compose project is named `glyph-pool`, so `make backup` reaches
the same `postgres` container even though the host runs the overlay model. It
still reads `infra/.env` for interpolation; keep `POSTGRES_PASSWORD` and
`BETTER_AUTH_SECRET` there. Never run `make backup` from a checkout whose
`POSTGRES_*` values point at a different environment than the one you intend to
dump.

Re-verify a dump copied from elsewhere before trusting it:

```bash
make backup-verify FILE=backups/glyph-pool-<timestamp>.dump
head -20 backups/glyph-pool-<timestamp>.dump.toc
```

When the `.sha256` sidecar is present next to the dump, `backup-verify` checks
the archive against it before running `pg_restore --list`.

Encrypt before the dump leaves the host:

```bash
age-keygen -o ~/glyph-pool-age.key          # once, offline
chmod 600 ~/glyph-pool-age.key
AGE_RECIPIENT=$(age-keygen -y ~/glyph-pool-age.key)

latest=$(ls -t backups/*.dump | head -1)
age --encrypt --recipient "$AGE_RECIPIENT" \
  --output "${latest}.age" "$latest"
sha256sum "${latest}.age" > "${latest}.age.sha256"
```

Upload to the private backup bucket with a scoped R2 token:

```bash
export AWS_ACCESS_KEY_ID="$R2_ACCESS_KEY_ID"
export AWS_SECRET_ACCESS_KEY="$R2_SECRET_ACCESS_KEY"
aws s3 cp "${latest}.age" \
  "s3://${R2_BUCKET_BACKUPS}/postgres/daily/$(date -u +%Y/%m)/$(basename "${latest}.age")" \
  --endpoint-url "$R2_ENDPOINT"
aws s3 cp "${latest}.age.sha256" \
  "s3://${R2_BUCKET_BACKUPS}/postgres/daily/$(date -u +%Y/%m)/$(basename "${latest}.age.sha256")" \
  --endpoint-url "$R2_ENDPOINT"
aws s3 cp "${latest}.sha256" \
  "s3://${R2_BUCKET_BACKUPS}/postgres/daily/$(date -u +%Y/%m)/$(basename "${latest}.sha256")" \
  --endpoint-url "$R2_ENDPOINT"
```

The `.sha256` of the plaintext dump proves the restored data after decryption;
the `.age.sha256` proves the stored ciphertext without decrypting it. Upload
both alongside the object. Keep the `.toc` sidecar on the host for inspection;
it is not required to decrypt or restore.

`rclone copy` against an R2 remote is equivalent. Keep the `age` private key
offline and separate from the R2 credentials: a stolen R2 token must not
decrypt the ledger. R2 server-side encryption is enabled as a second layer, not
as a substitute for client-side encryption.

Retention (adjust to policy; enforce with an R2 lifecycle rule):

| Tier | Keep | Example prefix |
| --- | --- | --- |
| Daily | 14 | `postgres/daily/YYYY/MM/` |
| Weekly | 8 | `postgres/weekly/` |
| Monthly | 6 | `postgres/monthly/` |
| Pre-migration / pre-restore | Until the next verified release | `postgres/manual/` |

Tag a copy before every migration, destructive maintenance, or restore. A
pre-restore dump is mandatory: the restore itself can be the incident.

There is no backup container in compose. Schedule the same target from cron or a
systemd timer on the host (or an external job that can reach the private
database), then alert on a missing object. The stack must be running for
`make backup`; the job fails loudly if it is not. `make backup` also writes
`backups/last-success` with the UTC timestamp of the last locally verified dump;
it does not mean the encrypted object reached R2. Because nothing in this stack
emits a backup-freshness metric, the scheduler must alert: Prometheus cannot see
a cron job that never ran. Monitor that file's mtime from the host, or use the
scheduler's failure notification. Alert separately on upload/presence of the
remote object.

## Restore drill

Run this quarterly on a host that is not production, using a real encrypted
dump. Record the result and the time to restore.

1. **Prepare**
   ```bash
   docker compose --env-file .env up -d postgres redis
   docker compose --env-file .env stop pool web
   ```
   The pool is the only Postgres writer; stopping it prevents writes during
   the swap. Leave payouts stopped until reconciliation completes.
2. **Decrypt and verify**
   ```bash
   age --decrypt --identity ~/glyph-pool-age.key \
     --output /tmp/restore.dump postgres/daily/2026/12/glyph-pool-...dump.age
   sha256sum /tmp/restore.dump          # compare with the stored plaintext checksum
   docker compose --env-file .env exec -T postgres pg_restore --list \
     < /tmp/restore.dump >/dev/null
   ```
   The sidecar records the original path, so compare the digest by hand when
   the dump was renamed. If the plaintext `.sha256` was not kept, verify the
   `.age.sha256` against the ciphertext before decrypting; that proves transport
   integrity only.
3. **Restore in place** (destructive; only after step 1)
   ```bash
   make restore FILE=/tmp/restore.dump CONFIRM=yes
   ```
   `make restore` refuses to run while the pool container is up, refuses an
   `.age` archive, and requires `CONFIRM=yes`. The equivalent direct command is
   ```bash
   docker compose --env-file .env exec -T postgres \
     sh -c 'pg_restore -U "$POSTGRES_USER" -d "$POSTGRES_DB" --clean --if-exists --no-owner' \
     < /tmp/restore.dump
   ```
   For a clean-room drill, restore into a new database or a fresh volume
   instead; never point production traffic at the drill database. On the VPS,
   stop the pool container and run `pg_restore` against the private database,
   or restore into a staging clone before promoting.
4. **Forward-migrate**
   ```bash
   make db-migrate
   ```
   On the VPS, run the pinned migrator once instead:
   ```bash
   docker compose -f compose.yaml -f compose.vps.yaml -f compose.release.yaml \
     --env-file .env --env-file .env.release run --rm migrator
   ```
   Migrations should be a no-op or forward-only. A failed migration means the
   dump predates a required schema step; stop and investigate.
5. **Verify structure**
   ```bash
   docker compose --env-file .env exec -T postgres \
     sh -c 'psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" \
       -c "SELECT relname, n_live_tup FROM pg_stat_user_tables ORDER BY n_live_tup DESC LIMIT 20;"'
   docker compose --env-file .env exec -T postgres \
     sh -c 'psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" \
       -c "SELECT conrelid::regclass AS table, conname FROM pg_constraint WHERE NOT convalidated;"'
   ```
   The second query must return no rows. Check that sequences are ahead of
   their tables' maximum IDs before accepting writes.
6. **Ledger integrity**
   - Confirm the restored ledger tip matches the value recorded when the backup
     was taken. The `.sha256`/`.toc` sidecars prove the archive is intact; they
     do not prove ledger content, so keep the tip in the drill log.
   - Run the pool's admin integrity endpoint and require `200` (a `409` means an imbalanced
     transaction or duplicate idempotency key):

     ```bash
     curl -fsS --cookie "$ADMIN_SESSION_COOKIE" \
       http://127.0.0.1:4000/v1/admin/accounting/integrity
     ```
   - Reconcile balances and pending credits against the provider's balances
     for the tenant. The provider verdict is authoritative for credit; do not
     resume payouts on a mismatch.
   - Capture a fresh backup immediately after verification.
7. **Resume**
   ```bash
   docker compose --env-file .env up -d pool web
   ```
   Bring the payout signer online only after reconciliation. Watch pool logs,
   provider assignment polling, and SSE reconnect before removing the
   maintenance banner/limit.

## Encryption and key management

- Client-side `age` (or GPG) encryption is required for every dump that leaves
  the host. Keep the private key offline, in a hardware token or a separate
  secret store, with a documented recovery custodian.
- Generate a new data key per environment; never reuse staging keys in
  production.
- Rotate recipients yearly: re-encrypt the retained set with the new recipient,
  then retire the old private key after the retention window.
- Keep R2 tokens scoped to `glyph-pool-backups` only. The backup job must not
  hold the pool's task-artifact or release tokens.
- Restrict bucket access to the backup runner and named operators; enable
  audit logging where available.

## Ledger integrity notes

The ledger is append-only application data, not a file to be hand-edited. A
restore is valid only when:

- the dump restores without errors and passes `pg_restore --list`;
- the restored ledger tip matches the value recorded when the backup was taken;
- `GET /v1/admin/accounting/integrity` returns `200` with no unbalanced transactions or duplicate
  keys;
- balances reconcile with the provider before any payout or credit is
  resumed; and
- no manual `UPDATE`/`DELETE` was used to make the numbers agree.

If reconciliation disagrees, preserve the restored database, the dump, and the
provider reports, and treat it as an incident. Do not "fix" balances by hand.

## Failure scenarios

| Scenario | Response |
| --- | --- |
| Backup job fails | Alert on the missing object; take an ad-hoc dump before continuing deploys |
| Corrupt dump | Try the previous tier (daily/weekly/monthly); keep the corrupt artifact for analysis |
| Restore slower than RTO | Restore offline, run the drill again with a larger instance; RPO/RTO are policy targets |
| R2 unavailable | Keep local encrypted dumps until upload succeeds; never delete local before verification |
| Key unavailable | Escalate to the key custodian; do not regenerate over existing ciphertext |
