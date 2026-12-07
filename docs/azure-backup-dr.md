# Ledgerline on Azure — backup and disaster recovery

Applies to the PostgreSQL Flexible Server (`psql-ledgerline-prod`)
deployed by `azure/terraform/`, `azure/bicep/` or
`azure/scripts/deploy.sh`. Nothing in this note has been tested on a
live server yet — the first restore drill is still to do.

## What is backed up, by default

| Item | Default | Notes |
|---|---|---|
| PostgreSQL automated backups | 7-day retention, point-in-time restore (PITR) | Configured by `db_backup_retention_days` (7–35) |
| Geo-redundant backup | Off | Enable `db_geo_redundant_backup` for a paired-region copy; costs more |
| Container App | No backup needed | Stateless; the image is in ACR and the config is in git |
| Key Vault | Soft-delete 7 days, purge protection on | Secrets recoverable for 7 days after deletion |
| Application Insights / Log Analytics | 30-day retention | Not backed up; export to storage if you need longer retention |

PostgreSQL Flexible Server takes automated full + transaction-log
backups; PITR restores to any point within the retention window (RPO:
minutes, effectively the last transaction log — typically under 5
minutes; RTO: time to provision a new server and replay, usually
15–30 minutes for this database size).

## Point-in-time restore (the normal recovery path)

Restore to a new server first — never restore over the live server
until you have verified the restored copy:

```bash
# Restore to 10 minutes ago, as a new server
az postgres flexible-server restore \
  --resource-group rg-ledgerline-prod \
  --name psql-ledgerline-prod-restored \
  --source-server psql-ledgerline-prod \
  --restore-time "$(date -u -d '10 minutes ago' +%Y-%m-%dT%H:%M:%SZ)"

# Check the restored data: connect from a machine in the VNet, or
# temporarily point a test Container App revision at it, then run:
#   GET https://<app-fqdn>/admin/audit
# All invariant counters must be 0 before you trust the restore.
```

If the restored copy is good, swap the app to it:

```bash
az containerapp update --resource-group rg-ledgerline-prod \
  --name ca-ledgerline-prod \
  --set-env-vars "LEDGER_DB_URL=jdbc:postgresql://psql-ledgerline-prod-restored.<region>.postgres.database.azure.com:5432/postgres?currentSchema=ledger&sslmode=require"
```

Then rename/replace the servers at the next maintenance window so the
naming matches the runbook again.

## Full-region failure (geo-redundant backups on)

If `db_geo_redundant_backup` was enabled, a geo-restore creates a new
server in the paired region from the latest geo-redundant backup:

```bash
az postgres flexible-server geo-restore \
  --resource-group rg-ledgerline-prod-dr \
  --name psql-ledgerline-prod-dr \
  --source-server psql-ledgerline-prod \
  --location <paired-region>
```

The Container App, VNet, Key Vault and ACR are regional resources and
must be re-created in the paired region (re-run the Terraform/Bicep
deployment with `location` set to the paired region, then point the app
at the restored server). Geo-restore RPO is up to 1 hour (the
geo-redundant backup lags the primary); RTO is the time to re-deploy
the stack plus the restore, realistically 1–2 hours for this setup.

With geo-redundant backup off (the default), a region loss means the
database is recoverable only from a manual export — see below.

## Manual export (before risky changes)

Before any schema change, major deploy or teardown, take an export.
Run this from a machine inside the VNet (the server has no public
access), with the password from Key Vault:

```bash
DB_PASSWORD="$(az keyvault secret show --vault-name kv-ledgerlineprod \
  --name ledger-db-password --query value -o tsv)"
PGPASSWORD="$DB_PASSWORD" pg_dump \
  -h psql-ledgerline-prod.<region>.postgres.database.azure.com \
  -U ledgeradmin -d postgres -n ledger \
  -f "ledgerline-backup-$(date +%Y%m%d-%H%M).sql"
```

Keep the export somewhere durable (Azure Storage, not the VM you ran
it on). Restore with `psql -f` into a fresh database, then run
`/admin/audit` before pointing the app at it.

## Restore drill (still to do)

The first drill has not been run. When it is run, record here:

- [ ] PITR restore to a new server, audit clean, app pointed at it
- [ ] Time from "restore started" to "app serving clean audit" (RTO)
- [ ] Oldest restorable point verified (retention actually holds)
- [ ] Geo-restore attempted (only if geo-redundant backup is enabled)

## What is NOT covered

- **Outbox events**: the outbox table lives in the same database, so a
  PITR restore also restores unpublished outbox rows. With the `log`
  sink there is no external broker state to reconcile; if the Kafka sink
  is enabled later, a restore must also consider events already
  published to the topic (consumers dedupe by `event-id`, so replays
  are safe).
- **Stripe state**: PaymentIntents and webhook events live in Stripe
  (test mode). A database restore does not touch Stripe; replayed
  webhooks are no-ops because `stripe_events.event_id` is a primary key.
- **Idempotency keys**: stored in `transfers`, so a restore to an
  earlier point can "forget" a transfer a client already saw as
  posted. A client retrying with the same key after such a restore
  would post the transfer again. This is inherent to PITR on an
  idempotency-keyed ledger; for a money-moving system the mitigation is
  to restore to the latest possible point and to reconcile against the
  client's records before re-enabling writes.
