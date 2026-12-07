# Chaos / failure drill — PROCEDURE (not yet run)

Status: **NOT RUN.** There was no Kubernetes cluster available on the
machine where this project was built (see README.md), so no drill was
executed and no recovery times were measured. The steps below are the
exact drill to run once the stack is live. Record the measured numbers
in the table at the bottom and do not quote any number before it is
measured.

Prereqs: stack applied and healthy (`kubectl -n ledgerline get pods` all
Running, `curl` to the app returns 201 on a transfer). Keep a terminal
tailing the app logs: `kubectl -n ledgerline logs -l app.kubernetes.io/component=app -f`.

## Drill 1 — Kill one app pod
Goal: prove the Service stays up and the readiness probe keeps bad pods
out of rotation.

```bash
# Baseline: create two accounts and post one transfer, note the transfer id.
kubectl -n ledgerline port-forward svc/ledgerline 8080:80 &
curl -s -X POST localhost:8080/accounts -H 'Content-Type: application/json' -d '{"name":"alice","currency":"GBP"}' | tee /tmp/alice.json
# (repeat for bob, then a deposit + a transfer — see README "Smoke test".)

# Kill one of the two app pods.
kubectl -n ledgerline delete pod -l app.kubernetes.io/component=app --field-selector=status.phase=Running | head -1
# Watch: the Deployment creates a replacement; the old pod leaves the
# Service endpoints as soon as its readiness probe fails.
kubectl -n ledgerline get pods -w
kubectl -n ledgerline get endpoints ledgerline

# While the replacement starts, repeat the transfer smoke test in a loop
# (5 requests, 2 s apart). Expected: every request returns 201 (or a
# replayed 200 with Idempotent-Replayed: true for a retried key) — no
# connection refused, no 5xx.
```

Record: time from `delete pod` to the replacement pod Ready, and how many
of the 5 looped requests failed (expect 0).

## Drill 2 — Kill Postgres briefly
Goal: prove the app degrades cleanly and the transactional outbox holds
events until the database is back.

```bash
# Stop Postgres for ~60 s (scale the StatefulSet to 0, then back to 1).
kubectl -n ledgerline scale statefulset postgres --replicas=0
# During the outage, attempt one transfer. Expected: the request fails
# (5xx or connection error) — money must NOT move without the database.
# The app has no circuit breaker; the failure surfaces as a 500.
sleep 60
kubectl -n ledgerline scale statefulset postgres --replicas=1
kubectl -n ledgerline rollout status statefulset/postgres

# After Postgres is Ready again, repeat the same transfer with the SAME
# Idempotency-Key. Expected: it posts exactly once (201). Then check the
# audit: GET /admin/audit must show 0 unbalanced, 0 double-spends.
# If the outbox sink is kafka, check the event arrives in ledger.events:
#   kubectl -n ledgerline exec statefulset/redpanda -- rpk topic consume ledger.events
```

Record: whether the transfer during the outage moved money (expect: no),
whether the retry posted exactly once, and the audit output.

## Drill 3 — Kill Redpanda briefly (kafka sink only)
Goal: prove the outbox holds unpublished rows and delivers them when the
broker returns (at-least-once).

```bash
kubectl -n ledgerline scale statefulset redpanda --replicas=0
# Post a transfer. Expected: the transfer itself still posts (the outbox
# row is written in the same DB transaction); the row stays unpublished.
sleep 60
kubectl -n ledgerline scale statefulset redpanda --replicas=1
kubectl -n ledgerline rollout status statefulset/redpanda
# Within a few seconds the poller retries and the event appears in
# ledger.events. Consume the topic and confirm the transfer's event-id
# arrives exactly once in the log (consumers must dedupe by event-id —
# a crash between ack and commit can re-send, per the repo README).
```

Record: whether the transfer posted during the broker outage, and the
delay until its event appeared in the topic after Redpanda returned.

## Results table (fill in only after running)

| Drill | Date | Measured outcome |
|---|---|---|
| 1 — kill app pod | _not run_ | _ |
| 2 — kill Postgres 60 s | _not run_ | _ |
| 3 — kill Redpanda 60 s | _not run_ | _ |
