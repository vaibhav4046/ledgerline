# Ledgerline on Kubernetes

Deploys Vaibhav's [Ledgerline](https://github.com/vaibhav4046/ledgerline)
(Java 21 + Spring Boot double-entry payments ledger) to Kubernetes with
real observability: Prometheus scraping, a Grafana dashboard, alerting
rules, and a failure drill. Built as honest production-ops evidence for
infrastructure engineering roles.

## Status — read this first

**This stack has NOT been deployed live.** The machine it was built on
has no Docker, no kubectl, no Java and only ~224 MiB of free RAM, so no
cluster could run here. Everything below was validated statically (see
"Verification"), and nothing in this repo claims a live deployment.
The next step is to run it on a machine with Docker — Vaibhav's laptop
with kind, or a small cloud cluster — and record the measured results.

## The app (verified from the repo, 7 Dec 2026)

- Java 21 + Spring Boot 3.3.5, `JdbcTemplate` (no ORM), PostgreSQL 16.
- Double-entry bookkeeping: every transfer writes two entries summing to
  zero; PostgreSQL enforces it with a deferred constraint trigger, so a
  bug in the Java code cannot leave the books unbalanced.
- Idempotent transfers: `Idempotency-Key` header, SHA-256 request hash,
  `409` on a reused key with a different body, `Idempotent-Replayed`
  header on replays.
- Stripe test-mode PaymentIntents + webhooks (HMAC-SHA256, 300 s
  tolerance, replay-safe). No key configured → `/payments/intents`
  returns 503. Live keys are refused by the app.
- Transactional outbox → Kafka (`ledger.events` topic), idempotent
  producer, `acks=all`, at-least-once. Sink selectable: `log` (default)
  or `kafka`. Poller claims rows with `FOR UPDATE SKIP LOCKED`.
- Tests: 19 JUnit 5 + Testcontainers tests (32-thread concurrency tests
  included), run in CI on GitHub Actions.
- Load test (k6, repo's own recorded results — see "Numbers" below).

## Architecture

```mermaid
flowchart TB
    client([Client]) -->|HTTP :80| ing[Ingress\nledgerline.local\n— optional]
    ing --> svc[Service ledgerline\nClusterIP :80]
    svc --> app1[Ledgerline pod 1\n:8080]
    svc --> app2[Ledgerline pod 2\n:8080]
    app1 --> pg[(Postgres 16\nStatefulSet)]
    app2 --> pg
    app1 --> rp[(Redpanda\nKafka API :9092)]
    app2 --> rp
    prom[Prometheus] -->|scrape /actuator/prometheus| svc
    prom -->|scrape :9187| pg
    graf[Grafana] -->|PromQL| prom
```

## What's in this project

| Path | What it is |
|---|---|
| `k8s/` | App stack: Namespace, Postgres StatefulSet + Service (with postgres-exporter sidecar), Redpanda StatefulSet + Service, app Deployment (2 replicas, Actuator liveness/readiness probes, resource limits, non-root uid 10001), Service, ConfigMap, Secret template, HPA (CPU 70%, 2–6 replicas), PodDisruptionBudget, NetworkPolicies, optional Ingress, `kustomization.yaml` |
| `observability/` | Prometheus Deployment + Service + scrape config + 4 alert rules, Grafana Deployment + Service + provisioning + 7-panel dashboard (JVM heap, HTTP rate by status, transfer p95, transfer rate, 5xx rate, Hikari pool, Postgres connections) |
| `patches/actuator-prometheus.patch` | The ONE app change needed: add `micrometer-registry-prometheus` (runtime scope) to `pom.xml`. Applies cleanly to a fresh clone (`git apply --check` verified). No application.yml change needed — the Prometheus endpoint is exposed via the `MANAGEMENT_ENDPOINTS_WEB_EXPOSURE_INCLUDE` env var in `k8s/app-configmap.yaml`. No app code is changed. |
| `docs/chaos-drill.md` | Failure drill procedure (kill app pod, kill Postgres 60 s, kill Redpanda 60 s). **Not run yet** — results table is empty until it is. |
| `repo/` | Read-only clone of github.com/vaibhav4046/ledgerline (reference only; do not edit). |
| `bin/` | kubectl v1.37.3 + kubeconform v0.8.0 used for validation. |
| `github-handoff.md` | Exact files to add to the Ledgerline repo + push commands. |

## Run it (on a machine with Docker)

```bash
# 1. Cluster (kind, 4 GB RAM free recommended)
kind create cluster --name ledgerline
kubectl apply -f https://github.com/kubernetes-sigs/metrics-server/releases/latest/download/components.yaml
# kind needs --kubelet-insecure-tls on the metrics-server args for the HPA.

# 2. Apply the app change, build the image, load it into kind
cd <ledgerline repo>
git apply /path/to/ledgerline-k8s/patches/actuator-prometheus.patch
docker build -t ledgerline:local .
kind load docker-image ledgerline:local --name ledgerline

# 3. Secrets (never commit real values — the files in k8s/ are templates)
kubectl -n ledgerline create secret generic ledgerline-secret \
  --from-literal=LEDGER_DB_PASSWORD='<redacted>' \
  --from-literal=STRIPE_SECRET_KEY='' \
  --from-literal=STRIPE_WEBHOOK_SECRET=''
kubectl -n ledgerline create secret generic grafana-admin \
  --from-literal=GF_SECURITY_ADMIN_PASSWORD='<redacted>'

# 4. Apply
kubectl apply -k /path/to/ledgerline-k8s/k8s
kubectl apply -f /path/to/ledgerline-k8s/observability
kubectl -n ledgerline wait --for=condition=ready pod -l app.kubernetes.io/component=app --timeout=180s

# 5. Smoke test
kubectl -n ledgerline port-forward svc/ledgerline 8080:80 &
curl -s -X POST localhost:8080/accounts -H 'Content-Type: application/json' -d '{"name":"alice","currency":"GBP"}'
curl -s localhost:8080/admin/audit
curl -s localhost:8080/actuator/prometheus | head -20

# 6. Dashboards
kubectl -n ledgerline port-forward svc/prometheus 9090:9090 &   # http://localhost:9090 (alerts, targets)
kubectl -n ledgerline port-forward svc/grafana 3000:3000 &      # http://localhost:3000 (admin / your password)
```

Optional Ingress: install ingress-nginx for kind, then
`kubectl apply -f k8s/ingress.yaml` and add `127.0.0.1 ledgerline.local`
to /etc/hosts.

## Verification (what was actually checked, 7 Dec 2026)

| Check | Result |
|---|---|
| YAML parse of all 20 manifest files | Pass |
| kubeconform strict, K8s 1.30 schemas | 27/27 valid, 0 invalid (1 skipped: kustomization.yaml, which kubeconform does not validate) |
| `kubectl kustomize k8s/` renders | 16 resources |
| Referential integrity (Service selectors ↔ pod labels, ConfigMap/Secret/PVC refs, HPA/PDB targets, Ingress backend, Prometheus targets) | No problems (27 resources checked) |
| `patches/actuator-prometheus.patch` applies to a fresh clone | `git apply --check` clean; 8 insertions |
| Grafana dashboard JSON parses; identical copy in the ConfigMap | Pass, 7 panels |
| Prometheus config + rules parse | 3 scrape jobs, 4 alert rules |
| `kubectl apply --dry-run=client` | **Not possible without a cluster** — kubectl needs the server's API discovery even for client dry-run. This is a gap in validation, not a pass. |
| Live cluster deploy, pod kill drill, k6 rerun | **Not run** — no cluster available on the build machine. |

## Numbers

No numbers in this project were measured by running the stack — there
was no cluster to run it on. The only performance numbers that exist are
the repo's own recorded results, from its `results/` folder and README
(GitHub Actions ubuntu-latest runner, 4 vCPU, 15 GiB RAM, app + Postgres
+ k6 co-located):

- 764 transfers/s achieved against an 800/s target (p95 169.45 ms);
  at 200/s, p99 8.36 ms.
- 42,879 posted transfers in the 800/s run: 0 unbalanced transfers,
  0 double-spends, 0 duplicate idempotency keys, 0 global balance errors.

These are the repo's numbers, attributed as such. They are **not** a
rerun and **not** Kubernetes numbers. Re-run the k6 test against the
cluster (see `loadtest/transfers.js` in the repo) and record the real
results before quoting any Kubernetes figure.

## What is NOT proven yet

- That the manifests apply cleanly to a real cluster (server-side dry-run
  / `kubectl apply` not run).
- That the app starts under these probes and limits (readiness/liveness
  timings are standard Spring Boot values, not measured here).
- That Prometheus scrapes the app (the `/actuator/prometheus` endpoint
  exists only after the pom patch is applied and the image rebuilt).
- That the HPA scales (needs metrics-server; untested).
- That NetworkPolicy is enforced (kind's default CNI does not enforce
  it; needs Calico/Cilium).
- That the chaos drills pass (procedure written, not run).
- Multi-node behaviour, real cloud load balancing, TLS, auth. The repo
  itself notes `/admin/audit` and account creation are open — a real
  deployment needs auth and rate limits.
