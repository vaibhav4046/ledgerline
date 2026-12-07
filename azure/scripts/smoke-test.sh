#!/usr/bin/env bash
# Ledgerline on Azure — smoke test for a deployed app.
#
# Usage (from the repo root, on your own machine):
#   APP_URL=https://ca-ledgerline-prod.uksouth.azurecontainerapps.io \
#     bash azure/scripts/smoke-test.sh
#
# What it checks:
#   1. GET /actuator/health returns UP.
#   2. A deposit + a transfer post correctly, exactly once (idempotency).
#   3. GET /admin/audit reports no unbalanced transfers, no double-spends.
#
# It uses fresh idempotency keys on every run, so it is safe to run
# repeatedly. It creates two accounts and moves 100 minor units between
# them; the money is test data in the deployment's own database.
set -euo pipefail

APP_URL="${APP_URL:?Set APP_URL, e.g. APP_URL=https://ca-ledgerline-prod.uksouth.azurecontainerapps.io}"
command -v curl >/dev/null 2>&1 || { echo "ERROR: curl is not installed." >&2; exit 1; }
command -v jq >/dev/null 2>&1 || { echo "ERROR: jq is not installed." >&2; exit 1; }

fail() { echo "FAIL: $*" >&2; exit 1; }
KEY_SUFFIX="$(date +%s)-$RANDOM"

echo "== Health =="
HEALTH="$(curl -sS -w '\n%{http_code}' "${APP_URL}/actuator/health")"
HEALTH_BODY="$(echo "$HEALTH" | head -n -1)"
HEALTH_CODE="$(echo "$HEALTH" | tail -n 1)"
[ "$HEALTH_CODE" = "200" ] || fail "health returned HTTP ${HEALTH_CODE}: ${HEALTH_BODY}"
echo "$HEALTH_BODY" | jq -e '.status == "UP"' >/dev/null || fail "health status is not UP: ${HEALTH_BODY}"
echo "OK: health is UP"

echo "== Create accounts =="
ALICE="$(curl -sS -X POST "${APP_URL}/accounts" -H 'Content-Type: application/json' \
  -d '{"name":"smoke-alice","currency":"GBP"}')"
ALICE_ID="$(echo "$ALICE" | jq -r '.id')"
[ "$ALICE_ID" != "null" ] && [ -n "$ALICE_ID" ] || fail "could not create alice: ${ALICE}"
BOB="$(curl -sS -X POST "${APP_URL}/accounts" -H 'Content-Type: application/json' \
  -d '{"name":"smoke-bob","currency":"GBP"}')"
BOB_ID="$(echo "$BOB" | jq -r '.id')"
[ "$BOB_ID" != "null" ] && [ -n "$BOB_ID" ] || fail "could not create bob: ${BOB}"

echo "== Deposit 1000 to alice (idempotent) =="
DEPOSIT="$(curl -sS -w '\n%{http_code}' -X POST "${APP_URL}/accounts/${ALICE_ID}/deposits" \
  -H 'Content-Type: application/json' -H "Idempotency-Key: smoke-deposit-${KEY_SUFFIX}" \
  -d '{"amount":1000,"currency":"GBP"}')"
[ "$(echo "$DEPOSIT" | tail -n 1)" = "201" ] || fail "deposit failed: ${DEPOSIT}"

echo "== Transfer 100 alice -> bob, sent twice with the same key =="
TRANSFER_BODY="{\"fromAccountId\":\"${ALICE_ID}\",\"toAccountId\":\"${BOB_ID}\",\"amount\":100,\"currency\":\"GBP\"}"
T1="$(curl -sS -X POST "${APP_URL}/transfers" -H 'Content-Type: application/json' \
  -H "Idempotency-Key: smoke-transfer-${KEY_SUFFIX}" -d "$TRANSFER_BODY")"
T2="$(curl -sS -X POST "${APP_URL}/transfers" -H 'Content-Type: application/json' \
  -H "Idempotency-Key: smoke-transfer-${KEY_SUFFIX}" -d "$TRANSFER_BODY")"
T1_ID="$(echo "$T1" | jq -r '.id')"
T2_ID="$(echo "$T2" | jq -r '.id')"
[ "$T1_ID" != "null" ] && [ "$T1_ID" = "$T2_ID" ] || fail "idempotent replay returned different transfers: ${T1} vs ${T2}"
echo "OK: replay returned the same transfer id ${T1_ID}"

echo "== Balances =="
ALICE_BAL="$(curl -sS "${APP_URL}/accounts/${ALICE_ID}" | jq -r '.balance')"
BOB_BAL="$(curl -sS "${APP_URL}/accounts/${BOB_ID}" | jq -r '.balance')"
[ "$ALICE_BAL" = "900" ] || fail "alice balance is ${ALICE_BAL}, expected 900"
[ "$BOB_BAL" = "100" ] || fail "bob balance is ${BOB_BAL}, expected 100"
echo "OK: alice=900 bob=100"

echo "== Audit =="
AUDIT="$(curl -sS "${APP_URL}/admin/audit")"
echo "$AUDIT" | jq -e '.transfersWithNonZeroSum == 0 and .accountsWhereBalanceNeEntrySum == 0 and .negativeNonSystemAccounts == 0 and .globalBalanceSum == 0 and .duplicateIdempotencyKeys == 0' >/dev/null \
  || fail "audit is not clean: ${AUDIT}"
echo "OK: audit clean — ${AUDIT}"

echo ""
echo "Smoke test passed."
