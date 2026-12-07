# Ledgerline on Azure

Deploys Ledgerline (Java 21 + Spring Boot double-entry payments ledger,
PostgreSQL 16) to Azure. This is the Azure path — the Kubernetes path
lives in `k8s/` on the `k8s-observability` branch and is a separate
deployment, not a prerequisite for this one.

## Status — read this first

**This stack has NOT been deployed.** It was built and validated
statically on a machine with no Azure credentials, so no resources exist
yet and no Azure measurements exist. The deployment is your step, from
your own machine — see [docs/azure-runbook.md](../docs/azure-runbook.md).

### Measured results still missing

- The deployment itself (no Azure resources have been created).
- Live latency / throughput numbers on Azure (the repo's recorded k6
  numbers — 764 transfers/s, 0 unbalanced, 0 double-spends over 42,879
  transfers — were measured on a GitHub Actions runner, not on Azure,
  and are quoted here only as the repo's recorded results).
- A k6 load-test run against the Azure deployment.
- Alert firing / workbook behaviour under real traffic.

Record measured numbers in this file once they exist; do not claim them
before then.

## Architecture

```
                          Azure (uksouth)
  client ── HTTPS ──▶ Container Apps ingress ──▶ Ledgerline (Java 21, :8080)
                                                          │  JDBC, sslmode=require
                                                          ▼
                                              PostgreSQL Flexible Server 16
                                              (private, VNet-only, PITR 7d)
                                                          │
  Container Apps ── logs/metrics ──▶ Log Analytics ──▶ Application Insights
  Secrets (DB password, Stripe test keys) ──▶ Key Vault (RBAC, purge protection)
  Image ──▶ Azure Container Registry (Basic)
```

Why Container Apps and not App Service: the app already ships as a
Docker image (see the repo `Dockerfile`), is stateless, and is
configured entirely through environment variables. Container Apps runs
that image as-is, gives HTTP ingress with liveness/readiness probes
(`/actuator/health/liveness`, `/actuator/health/readiness`), scales on
HTTP traffic, and needs no App Service plan sizing.

What this pack deliberately does **not** provision:

- **No Kafka / Event Hubs.** The outbox sink stays on `log` (the app
  default), so outbox events are logged, not published. The Kafka
  outbox path exists in the app (`LEDGER_OUTBOX_SINK=kafka`) and in the
  k8s pack; on Azure the equivalent is Event Hubs with its Kafka
  endpoint, which is a follow-up, not part of this first deployment.
- **No public database access.** PostgreSQL is VNet-only with a private
  DNS zone; the only way in is through the app or a jump host in the VNet.
- **No Stripe live keys.** Stripe is test-mode only by app design
  (the app refuses non-`sk_test_` keys). Leave the Stripe variables
  empty and `/payments/intents` returns 503, exactly as it does locally.

## What's in this pack

| Path | What it is |
|---|---|
| `azure/terraform/` | Terraform (~4.x azurerm): resource group, VNet + subnets + NSG, private DNS, Key Vault, PostgreSQL Flexible Server 16, ACR, Container Apps environment + app, Log Analytics, Application Insights, diagnostic settings, 4 alert rules, workbook |
| `azure/bicep/` | Bicep alternative for the same infrastructure (`main.bicep`, `alerts.bicep`, `main.bicepparam`). Pick Terraform **or** Bicep, never both on the same resource group |
| `azure/scripts/deploy.sh` | Azure CLI step-by-step deployment (the non-IaC path) |
| `azure/scripts/build-and-push.sh` | Builds the image, adds the Application Insights Java agent, pushes to ACR |
| `azure/scripts/smoke-test.sh` | Health + idempotent deposit/transfer + audit check against a live deployment |
| `azure/scripts/teardown.sh` | Deletes the whole resource group |
| `azure/docker/Dockerfile.appinsights` | Overlay image adding the Application Insights Java agent (no code changes) |
| `azure/monitoring/workbook.json` | Operations workbook: request rate, transfer p50/p95/p99, failed transfers, exceptions, console logs, DB CPU, outbox traces |
| `azure/monitoring/workbook-deploy.json` | ARM template that deploys the workbook (used by `deploy.sh`) |
| `docs/azure-runbook.md` | Deployment runbook + operations SOP (prerequisites, deploy, verify, operate, incidents) |
| `docs/azure-backup-dr.md` | Backup and disaster-recovery notes (PITR, retention, restore steps) |

## Deploy (pick one path)

### Terraform

```bash
cd azure/terraform
terraform init
terraform plan -var alert_email="you@example.com"
terraform apply -var alert_email="you@example.com"
bash ../scripts/build-and-push.sh   # builds the image and pushes it to ACR
```

Terraform creates the Container App pointing at
`ledgerline:latest` in ACR; push the image first (or run
`build-and-push.sh` before `apply` — either order works as long as the
image exists before the first request hits the app).

### Bicep

```bash
az group create --name rg-ledgerline-prod --location uksouth
bash azure/scripts/build-and-push.sh   # needs the RG + ACR to exist; see note below
az deployment group create --resource-group rg-ledgerline-prod \
  --template-file azure/bicep/main.bicep \
  --parameters azure/bicep/main.bicepparam \
  --parameters dbPassword="$(openssl rand -base64 24)"
```

Note: Bicep does not generate the DB password or create the ACR before
the image is pushed, so the smoothest Bicep order is: create the
resource group, run `deploy.sh` up to step 5, or simply use the CLI
script below for the first deployment and Bicep for later changes.

### Azure CLI (no IaC)

```bash
bash azure/scripts/deploy.sh
```

This creates everything step by step, including generating the DB
password into Key Vault, building and pushing the image, and wiring
alerts and the workbook.

## Verify

```bash
APP_URL=https://<app-fqdn> bash azure/scripts/smoke-test.sh
```

The script checks `/actuator/health`, posts a deposit and a transfer
twice with the same idempotency key (both must return the same transfer
id), checks the balances, and requires `/admin/audit` to be clean
(`transfersWithNonZeroSum`, `accountsWhereBalanceNeEntrySum`,
`negativeNonSystemAccounts`, `globalBalanceSum`,
`duplicateIdempotencyKeys` all 0).

Useful KQL queries for the first hour are in
[docs/azure-runbook.md](../docs/azure-runbook.md#verify-in-the-portal).

## Cost (rough, uksouth, idle)

| Resource | Size | Approx. |
|---|---|---|
| PostgreSQL Flexible Server | B1ms burstable, 32 GB | ~£12–15/mo |
| Container Apps | consumption, 0.5 vCPU / 1 Gi, min 1 replica | ~£5–15/mo at low traffic |
| ACR | Basic | ~£4/mo |
| Log Analytics | PerGB2018, 30-day retention | pay per GB ingested |
| Application Insights | workspace-based | included in Log Analytics ingestion |
| Key Vault | Standard | ~£0.03/10k operations |

Expect roughly **£25–45/month at idle**. Check the Azure pricing
calculator before deploying, and run `azure/scripts/teardown.sh` when
you are done experimenting.

## App configuration on Azure

Environment variables set on the Container App (same names as
`docker-compose.yml` / `application.yml`):

| Variable | Value on Azure |
|---|---|
| `LEDGER_DB_URL` | `jdbc:postgresql://<psql-fqdn>:5432/postgres?currentSchema=ledger&sslmode=require` |
| `LEDGER_DB_USER` | `ledgeradmin` |
| `LEDGER_DB_PASSWORD` | Container App secret, value from Key Vault |
| `LEDGER_DB_SCHEMA` | `ledger` |
| `LEDGER_OUTBOX_SINK` | `log` |
| `APPLICATIONINSIGHTS_CONNECTION_STRING` | From the Application Insights resource |
| `MANAGEMENT_ENDPOINTS_WEB_EXPOSURE_INCLUDE` | `health` |
| `STRIPE_SECRET_KEY` / `STRIPE_WEBHOOK_SECRET` | Only if set; test-mode only |

Flyway runs on app startup and creates the `ledger` schema and tables,
so there is no manual migration step after deploy.

## Validation (static, on the build machine)

| Check | Result |
|---|---|
| `terraform fmt -check` | pass |
| `terraform init` + `terraform validate` (azurerm ~> 4.0) | pass, no warnings |
| `bicep build` (Bicep 0.49.2) | pass, no warnings |
| `bicep build-params` on `main.bicepparam` | pass |
| `bash -n` on all scripts | pass |
| `python -m json.tool` on `workbook.json` / `workbook-deploy.json` | pass |

No Azure credentials existed on the build machine, so no deployment,
no `az` command and no live check was run. See the PR description for
the exact versions used.
