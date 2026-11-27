# Architecture

## Services

| Service | Image | Port (localhost only) | Purpose |
|---|---|---|---|
| `postgres` | postgres:17.12-alpine | 55432 | `recon` schema; data in the `pgdata` volume |
| `carrier-api` | built from `api/` | 8001 | Carrier simulator: fixtures, fault injection, request counters |
| `results-api` | same image | 8000 | Read-only API over results, alerts and failures |
| `n8n-import` | n8nio/n8n:2.49.7 | – | One-shot. Imports the credential and the workflow, then publishes the workflow. Runs only when either has changed (hash in the n8n volume), and refuses while n8n is running |
| `n8n` | n8nio/n8n:2.49.7 | 5678 | Runs the workflow. Its own data (SQLite) is in the `n8ndata` volume |
| `n8n-setup` | n8nio/n8n:2.49.7 | – | Creates the demo owner and probes the webhook, then idles. Its health means the stack is ready |

Inside the network, n8n calls `http://carrier-api:8000` and connects to `postgres:5432` by
service name.

## Workflow, node by node

1. **Store webhook (POST)**: path `order-status-events`, response mode *Using 'Respond to
   Webhook' node*. Every branch ends in its own Respond node, so each outcome is visible on the
   canvas.
2. **Validate & normalize event** (Code): checks the body shape and ID formats, then maps
   `store_status` to the shared model. Lookups use `Object.hasOwn`, so `"constructor"` is not
   accepted as a status.
3. **Event valid?** (IF): false → **Respond 400 INVALID_EVENT**. Nothing after this point runs,
   so the carrier is never called.
4. **Look up event_id in PostgreSQL**: calls `recon.find_event($1::jsonb)` and returns
   `new | duplicate | conflict` plus the original result.
5. **Already processed?** (Switch):
   - `duplicate` → **Respond 200 DUPLICATE**
   - `conflict` → **Respond 409 CONFLICT**
   - `new` → carrier
6. **Carrier API: GET shipment** (HTTP Request): timeout 3000 ms, full response, *never error*
   (so 4xx/5xx come back as data), no retry. Its **error output** fires only when no HTTP answer
   arrived, which means a timeout or a connection problem.
7. **Classify transport failure** (Code): `timeout of 3000ms exceeded` → `CARRIER_TIMEOUT`
   (504); anything else → `CARRIER_ERROR` (502).
8. **Normalize & compare statuses** (Code): non-200, a body that is not JSON, a missing status,
   a tracking-id mismatch or an unknown carrier status all become `CARRIER_ERROR`. Otherwise it
   maps the carrier status and sets `MATCH` or `MISMATCH`.
9. **Carrier answer usable?** (IF): false → failure path.
10. **Statuses match?** (IF): true → **Save MATCH (no alert)**; false → **Save MISMATCH +
    operator alert**. Both call `recon.record_reconciliation($1::jsonb)`, which is one
    transaction.
11. **Stored, or lost a race?** (Switch on the function result):
    - `inserted` → **Respond 200 MATCH / MISMATCH**
    - `duplicate` → **Respond 200 DUPLICATE**
    - `conflict` → **Respond 409 CONFLICT**

    The last two are reached only when a parallel copy of the same event committed first.
12. **Log carrier failure**: `recon.record_carrier_failure`, an append-only log with no unique
    constraint. Then **Timeout or error?** (Switch) → **Respond 504 CARRIER_TIMEOUT** or
    **Respond 502 CARRIER_ERROR**.
13. Every PostgreSQL node has an error output that leads to **Respond 503 STORAGE_UNAVAILABLE**.
    With the postgres container stopped, the 503 was observed in about 4 s. The node's
    connection timeout (30 s) is the upper bound.

JavaScript appears in only three Code nodes (validation, transport classification and status
comparison). Routing is done by IF and Switch nodes.

## Data model (`db/init/01_schema.sql`)

- `recon.reconciliations`
  - `UNIQUE(event_id)`.
  - Raw and normalized statuses for both sides.
  - `CHECK`: the outcome must agree with the statuses (`MATCH` ⇔ equal statuses).
  - `CHECK`: both statuses must belong to the shared model.
- `recon.operator_alerts`: one row per mismatching event (`UNIQUE(event_id)`,
  `UNIQUE(reconciliation_id)`, foreign keys to the result). Holds `event_id`, `order_id`, both
  statuses, `message` and `created_at`.
- `recon.carrier_failures`: one row per failed attempt. It does not block re-delivery.
- `recon.record_reconciliation(jsonb)`:
  - Runs `INSERT … ON CONFLICT (event_id) DO NOTHING RETURNING id`.
  - If a row was inserted and the outcome is MISMATCH, it also inserts the alert.
  - Otherwise it runs `find_event` in a new statement, which sees the winner's committed row
    under READ COMMITTED, and returns `duplicate` or `conflict`.
  - A single CTE statement is avoided on purpose: in a race its snapshot could not see the
    winner's row.

## Retry semantics

| Situation | What the sender should do |
|---|---|
| 200 MATCH / MISMATCH / DUPLICATE | Done. Re-sending is safe and returns the same result |
| 409 CONFLICT | Do not retry; the event_id was reused with different data |
| 400 / 422 | Fix the payload |
| 504 / 502 / 503 | Re-deliver the same event later. Nothing was stored except a failure log row |

## Verified acceptance checklist

| Scenario | Expected | Evidence |
|---|---|---|
| Clean start from README | `docker compose up -d --build --wait` exits 0, then the first request succeeds | demo run on a fresh volume |
| Matching statuses | 1 result, 0 alerts | demo step 1 |
| Mismatch | 1 result, 1 alert with both statuses | demo step 2 |
| Sequential duplicate | DUPLICATE, carrier not called again, alerts = 1 | demo step 3 |
| Concurrent duplicate | two carrier lookups, 1 result, 1 alert | demo step 4, pytest race tests |
| Same event_id, different data | 409, original kept | demo step 5 |
| Invalid payload | 4xx, carrier request counter unchanged | demo step 6 |
| Carrier timeout | 504, no alert; same event later 200 | demo step 7 |
| Carrier error / bad answer | 502, no alert, re-deliverable | demo step 8 |
| Restart | results kept, replay = DUPLICATE, no new rows (`restart` and `down`/`up`) | `scripts/restart-check.ps1` |
| Repeatable | the demo runs again without wiping the database | consecutive demo runs |
