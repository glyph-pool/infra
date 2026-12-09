# Backup and restore

Postgres holds the authoritative ledger (shares, verdicts, credit, balances,
sessions metadata). Redis holds reconstructible state (sessions, leases,
idempotency cache, SSE fan-out) and is not backed up as a source of truth. R2
holds releases, task artifacts, and the encrypted database dumps.

Backups are logical `pg_dump` custom-format archives. That keeps restores
portable across Postgres 17 minor upgrades and lets a dump be verified without
starting the stack. For minute-level RPO, add WAL archiving (pgBackRest or a
managed Postgres offering) later; this scaffold targets a daily RPO.

## What is backed up

| Data | Location | Method |
| --- | --- | --- |
| Ledger, accounts, assignments, verdicts, balances | Postgres | `pg_dump -Fc`, encrypted |
| Sessions, leases, idempotency cache | Redis | Not backed up; rebuilds |
| Releases, task artifacts | R2 | Versioning/lifecycle on the bucket |
| Compose env and configuration | Operator secret store | Not in git |

Never copy `.env` into a backup bucket. Provider tokens, the auth secret, and
R2 credentials are recoverable from the secret store, not from a database
dump.

## Taking a backup

```bash
cd infra
make backup
ls -lh backups/
```

The target runs `pg_dump -Fc` inside the Postgres container and writes
`backups/glyph-pool-<UTC timestamp>.dump`. It does not need the pool to be
stopped: `pg_dump` takes a consistent snapshot. Large databases can take
minutes; do not run it during a migration.

Verify the archive as soon as it is written:

```bash
docker compose --env-file .env exec -T postgres pg_restore --list \
  < backups/glyph-pool-<timestamp>.dump > /tmp/dump.toc
head -20 /tmp/dump.toc
```

Encrypt before the dump leaves the host:

```bash
age-keygen -o ~/glyph-pool-age.key          # once, offline
chmod 600 ~/glyph-pool-age.key
AGE_RECIPIENT=$(age-keygen -y ~/glyph-pool-age.key)

latest=$(ls -t backups/*.dump | head -1)
age --encrypt --recipient "$AGE_RECIPIENT" \
  --output "${latest}.age" "$latest"
```

Upload to the private backup bucket with a scoped R2 token:

```bash
export AWS_ACCESS_KEY_ID="$R2_ACCESS_KEY_ID"
export AWS_SECRET_ACCESS_KEY="$R2_SECRET_ACCESS_KEY"
aws s3 cp "${latest}.age" \
  "s3://${R2_BUCKET_BACKUPS}/postgres/$(date -u +%Y/%m)/$(basename "${latest}.age")" \
  --endpoint-url "$R2_ENDPOINT"
```

`rclone copy` against an R2 remote is equivalent. Keep the `age` private key
offline and separate from the R2 credentials: a stolen R2 token must not
decrypt the ledger. R2 server-side encryption is enabled as a second layer, not
as a substitute for client-side encryption.

Retention (adjust to policy; enforce with an R2 lifecycle rule):

| Tier | Keep | Example prefix |
| --- | --- | --- |
| Daily | 14 | `postgres/YYYY/MM/DD/` |
| Weekly | 8 | `postgres/weekly/` |
| Monthly | 6 | `postgres/monthly/` |
| Pre-migration / pre-restore | Until the next verified release | `postgres/manual/` |

Tag a copy before every migration, destructive maintenance, or restore. A
pre-restore dump is mandatory: the restore itself can be the incident.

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
     --output /tmp/restore.dump postgres/2026/12/glyph-pool-...dump.age
   docker compose --env-file .env exec -T postgres pg_restore --list \
     < /tmp/restore.dump >/dev/null
   ```
3. **Restore in place** (destructive; only after step 1)
   ```bash
   docker compose --env-file .env exec -T postgres \
     sh -c 'pg_restore -U "$POSTGRES_USER" -d "$POSTGRES_DB" --clean --if-exists --no-owner' \
     < /tmp/restore.dump
   ```
   For a clean-room drill, restore into a new database or a fresh volume
   instead; never point production traffic at the drill database.
4. **Forward-migrate**
   ```bash
   cd ../pool
   DATABASE_URL='postgres://glyph:<password>@127.0.0.1:5432/glyph_pool' \
     bun run db:migrate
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
   - Confirm the restored ledger tip matches the dump metadata captured at
     backup time (sequence/hash tip in the backup log).
   - Run the pool's ledger verification check (ledger module docs in `pool/`)
     and require a clean append-only chain with no gaps.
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
- the pool's ledger verification reports a continuous chain;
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
