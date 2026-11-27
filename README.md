# Order Status Reconciliation

A local, fully synthetic integration demo. An online store keeps its own order status and a
carrier keeps the delivery status, and the two can drift apart. When the store sends an event,
an **n8n** workflow asks the carrier for the current status, maps both statuses onto one shared
model and compares them. If they differ, it records an **operator alert** in PostgreSQL.

The operator can see which order needs attention, which two statuses were compared and which
event triggered the check. Duplicate deliveries, conflicting replays, invalid input, carrier
timeouts and carrier errors each get their own outcome.

![n8n workflow](docs/workflow.png)

| Component | Role |
|---|---|
| **n8n 2.49.7** | Webhook entry point, validation, carrier HTTP call (3000 ms timeout), status mapping and comparison, branching, error handling, HTTP response |
| **PostgreSQL 17.12** | `UNIQUE(event_id)`, atomic result + alert write, failure log. Data lives in a named volume |
| **FastAPI (Python 3.13)** | `carrier-api`: carrier simulator with fault injection and request counters. `results-api`: read-only API over the stored results |
| **Docker Compose** | Runs everything. Containers reach each other by service name; published ports are bound to `127.0.0.1` |

Out of scope for this release: real Slack or e-mail delivery, OAuth, a frontend and LLMs.
**In this demo, an operator notification is a row in `recon.operator_alerts`**, which you read
through the results API. The no-duplicates guarantee applies to that row.

## Quick start (Windows 11, PowerShell)

Requirements: Docker Desktop running and free local ports 5678, 8000, 8001 and 55432 (you can
change them in `.env`; see `.env.example`).

```powershell
cd order-status-reconciliation
docker compose up -d --build --wait          # or: powershell -ExecutionPolicy Bypass -File .\scripts\up.ps1
powershell -ExecutionPolicy Bypass -File .\scripts\demo.ps1
```

- `up --wait` returns once every service is healthy and the webhook has answered a probe. The
  first run pulls images and builds the API image, which takes a few minutes. Later starts take
  about 30 s.
- `demo.ps1` sends every scenario to the real webhook and checks the results in PostgreSQL. It
  prints `[PASS]`/`[FAIL]` per check and exits with code 1 if anything fails. Each run uses fresh
  IDs (`evt-<yyyyMMdd-HHmmss>-NN`), so you can repeat it without wiping data.
- If `docker` is not recognised, Docker Desktop's CLI is not on PATH. `scripts\up.ps1` and
  `scripts\restart-check.ps1` find it under `%LOCALAPPDATA%\Programs\DockerDesktop\resources\bin`
  automatically. For manual commands, run
  `$env:Path = "$env:LOCALAPPDATA\Programs\DockerDesktop\resources\bin;$env:Path"` first.

**No manual UI step is required.** The `n8n-import` service imports the PostgreSQL credential
(built from environment variables) and the workflow, then publishes it. The `n8n-setup` service
creates the demo owner account. To look at the workflow, open <http://localhost:5678> and log in
with **operator@example.com / DemoOperator1**. That account is for the demo only.

Other platforms (bash): `docker compose up -d --build --wait`, then send the requests from the
[curl section](#manual-requests). The scripts were tested with **Windows PowerShell 5.1 only**.
They avoid Windows-only APIs, but running them under `pwsh` on macOS or Linux has not been tested.

## Flow

```text
store event ──POST /webhook/order-status-events──► n8n
  Validate & normalize event ──invalid──► 400 INVALID_EVENT            (carrier not called)
  Look up event_id in PostgreSQL
     ├─ duplicate ──► 200 DUPLICATE  (original result, no carrier call, no new alert)
     ├─ conflict  ──► 409 CONFLICT   (original result kept)
     └─ new ──► Carrier API: GET /v1/shipments/{tracking_id}   (timeout 3000 ms, no retry)
                  ├─ no answer in time ─► log failure ─► 504 CARRIER_TIMEOUT  (retryable)
                  ├─ non-200 / not JSON / unknown status ─► log ─► 502 CARRIER_ERROR (retryable)
                  └─ usable ─► Statuses match?
                                 ├─ yes ─► Save MATCH (no alert)
                                 └─ no  ─► Save MISMATCH + operator alert   (one transaction)
                                         └─► Stored, or lost a race?
                                                ├─ inserted  ─► 200 MATCH / MISMATCH
                                                ├─ duplicate ─► 200 DUPLICATE
                                                └─ conflict  ─► 409 CONFLICT
  any database error ──► 503 STORAGE_UNAVAILABLE (retryable)
```

The workflow node names match the labels above. A branch-by-branch explanation is in
[docs/architecture.md](docs/architecture.md).

## Webhook contract

`POST http://localhost:5678/webhook/order-status-events`, `Content-Type: application/json`

```json
{ "event_id": "evt-001", "order_id": "ORD-001", "tracking_id": "TRK-001", "store_status": "shipped" }
```

- `event_id`, `order_id` and `tracking_id` are required strings of 1–64 characters from
  `[A-Za-z0-9._:-]`.
- `store_status` is required and must be one of the store statuses below (case-insensitive).
- Other fields are ignored.

### Status model

| Shared status | Store statuses | Carrier statuses |
|---|---|---|
| `processing` | `pending`, `processing` | `LABEL_CREATED` |
| `shipped` | `shipped` | `PICKED_UP`, `IN_TRANSIT`, `OUT_FOR_DELIVERY` |
| `delivered` | `delivered` | `DELIVERED` |
| `cancelled` | `cancelled` | `SHIPMENT_CANCELLED` |
| `returned` | `returned` | `RETURNED_TO_SENDER` |

An unknown value can never become a match:

- An unknown store status is rejected as `INVALID_EVENT`.
- An unknown carrier status is treated as `CARRIER_ERROR`.
- The database refuses to store a status outside the shared model (`CHECK` constraint).

### Outcomes

Every response has the same envelope: `outcome`, `http_status`, `event_id`, `message`,
`retryable`, `result` (the stored reconciliation including `alert`, or `null`), plus the fields
listed for each case.

| # | outcome | HTTP | Stored | Extra fields |
|---|---|---|---|---|
| 1 | `MATCH` | 200 | result, no alert | – |
| 2 | `MISMATCH` | 200 | result + alert (`event_id`, `order_id`, both statuses, `created_at`) in one transaction | – |
| 3 | `DUPLICATE` | 200 | nothing new; returns the original result and alert | `original_outcome` |
| 4 | `CONFLICT` | 409 | nothing; the original result is unchanged | `conflicting_fields`, `received` |
| 5 | `INVALID_EVENT` | 400 | nothing; carrier not called | `errors` |
| 5a | malformed JSON | 422 | rejected by n8n's body parser before the workflow runs, so the carrier is not called | n8n's `{code, message, hint}` |
| 6 | `CARRIER_TIMEOUT` | 504 | failure log row only, `retryable: true` | `error.detail`, `error.failure_id` |
| 7 | `CARRIER_ERROR` | 502 | failure log row only, `retryable: true` | `error.detail`, `error.failure_id` |
| – | `STORAGE_UNAVAILABLE` | 503 | outcome not confirmed, `retryable: true` | `error.detail` |

A `DUPLICATE` or `CONFLICT` is decided against the **first completed processing** of that
`event_id`. A conflict is any difference in `order_id`, `tracking_id` or `store_status`.
Failures (504/502) never write a result, so the same `event_id` can be re-delivered later and is
then processed normally.

Example `MISMATCH` response (abridged):

```json
{
  "outcome": "MISMATCH", "http_status": 200, "event_id": "evt-002", "retryable": false,
  "message": "Statuses differ (store: shipped, carrier: delivered). Operator alert #2 recorded.",
  "result": {
    "reconciliation_id": 5, "order_id": "ORD-002", "tracking_id": "TRK-002", "outcome": "MISMATCH",
    "store_status": { "raw": "shipped", "normalized": "shipped" },
    "carrier_status": { "raw": "DELIVERED", "normalized": "delivered" },
    "alert": { "alert_id": 2, "event_id": "evt-002", "order_id": "ORD-002", "store_status": "shipped",
               "carrier_status": "delivered", "created_at": "2026-11-26T22:48:59.325994+00:00",
               "message": "Order ORD-002: store says \"shipped\" but carrier says \"delivered\" (tracking TRK-002, event evt-002)" }
  }
}
```

## Duplicates and atomicity

- `recon.reconciliations.event_id` has a `UNIQUE` constraint. `recon.operator_alerts` is also
  `UNIQUE(event_id)`. Deduplication relies on these constraints, not on an in-memory check.
- The workflow writes through a single call, `SELECT recon.record_reconciliation($1::jsonb)`.
  Inside that call, `INSERT … ON CONFLICT (event_id) DO NOTHING` inserts the result and, for a
  mismatch, the alert. One function call is one statement and one transaction, so the result and
  the alert are committed together or not at all.
- **Parallel copies of one event:** both copies can pass the pre-check and both may call the
  carrier. That is allowed. The second `INSERT` then waits on the unique index until the first
  commits and inserts nothing. Its next statement sees the committed row, and it answers
  `DUPLICATE` (same payload) or `CONFLICT` (different payload). The first completed processing
  wins.
- The pre-check (`recon.find_event`) is only an optimisation: it lets sequential duplicates skip
  the carrier call. Correctness does not depend on it.

## Fixtures and fault injection

`fixtures/carrier/shipments.json` (synthetic):

| tracking_id | Carrier answer | Used for |
|---|---|---|
| TRK-001 | `IN_TRANSIT` | MATCH with `shipped` |
| TRK-002 | `DELIVERED` | MISMATCH with `shipped` |
| TRK-003 | `OUT_FOR_DELIVERY` after 1.5 s | parallel duplicate race |
| TRK-004 | `PICKED_UP` | timeout target (fault injected) |
| TRK-005 | HTTP 500 | CARRIER_ERROR |
| TRK-006 | HTTP 200 with an HTML body | CARRIER_ERROR |
| TRK-007 | `TELEPORTED` (unknown) | CARRIER_ERROR, never MATCH |
| TRK-008 | `SHIPMENT_CANCELLED` | MATCH with `cancelled` |
| anything else | HTTP 404 | CARRIER_ERROR |

Carrier simulator admin endpoints (`http://localhost:8001`, demo only):

- `PUT /admin/faults/{tracking_id}` with body `{"mode": "timeout" | "http_500" | "http_503" | "malformed"}`
  injects a fault. `timeout` holds the connection for 10 s, while n8n gives up after 3 s.
- `DELETE /admin/faults/{tracking_id}` clears the fault: the carrier has "recovered".
- `GET /admin/requests` and `GET /admin/requests/{tracking_id}` return lookup counters. They are
  the proof that the carrier was not called. Counters and faults reset when the container restarts.

## Looking at the results

Results API (`http://localhost:8000/docs` for Swagger):

```powershell
Invoke-RestMethod "http://localhost:8000/api/alerts?event_prefix=evt-"            # operator alerts, newest first
Invoke-RestMethod "http://localhost:8000/api/events/evt-001" | ConvertTo-Json -Depth 6   # one event + raw row counts
Invoke-RestMethod "http://localhost:8000/api/reconciliations?limit=20"
Invoke-RestMethod "http://localhost:8000/api/failures"                            # timeouts / carrier errors
Invoke-RestMethod "http://localhost:8000/api/summary?event_prefix=evt-20261126"   # counts for one demo run
```

SQL directly:

```powershell
docker compose exec postgres psql -U recon -d recon -c "SELECT event_id, order_id, store_status, carrier_status, created_at FROM recon.operator_alerts ORDER BY id DESC LIMIT 10;"
```

In n8n, the **Executions** tab shows each webhook call node by node. The `n8n_execution_id` column
links a stored row to its execution.

## Manual requests

PowerShell:

```powershell
$u = "http://localhost:5678/webhook/order-status-events"
$body = '{"event_id":"evt-manual-1","order_id":"ORD-900","tracking_id":"TRK-002","store_status":"shipped"}'
Invoke-RestMethod -Method Post -Uri $u -ContentType "application/json" -Body $body | ConvertTo-Json -Depth 6
# Non-2xx answers throw in Windows PowerShell 5.1; curl.exe shows them directly:
curl.exe -s -i -H "content-type: application/json" --data-binary "@fixtures/events/invalid.json" $u
# Timeout and recovery on one event:
curl.exe -s -X PUT -H "content-type: application/json" -d '{\"mode\":\"timeout\"}' http://localhost:8001/admin/faults/TRK-004
curl.exe -s -i -H "content-type: application/json" --data-binary "@fixtures/events/timeout.json" $u   # 504 after ~3 s
curl.exe -s -X DELETE http://localhost:8001/admin/faults/TRK-004
curl.exe -s -i -H "content-type: application/json" --data-binary "@fixtures/events/timeout.json" $u   # 200 MATCH
```

bash: `curl -s -i -H 'content-type: application/json' --data-binary @fixtures/events/match.json http://localhost:5678/webhook/order-status-events`

The files in `fixtures/events` use fixed IDs. A second send of the same file is a DUPLICATE by
design; use a new `event_id` to start over.

## Tests and checks

| Command | What it proves |
|---|---|
| `powershell -ExecutionPolicy Bypass -File .\scripts\demo.ps1` | All outcomes through the **real n8n webhook**, with DB row counts, carrier request counters and a real parallel race. Report in `artifacts/demo-runs/` |
| `powershell -ExecutionPolicy Bypass -File .\scripts\restart-check.ps1` | Both `docker compose restart` and `docker compose down` + `up` (volumes kept): stored results are still there, and replays are DUPLICATE with no new rows |
| `docker compose --profile test run --rm --build tests` | Python tests: carrier simulator, status-model consistency (reads the maps from the workflow JSON), SQL functions against a throw-away database, including an 8-thread race and the rollback of a result when the alert insert fails |

The tests create and drop their own database (`recon_test_*`); the demo data is not touched.

## Operations

| Task | Command |
|---|---|
| Logs | `docker compose logs -f n8n carrier-api` |
| Stop (keep data) | `docker compose down` |
| Start again | `docker compose up -d --wait` |
| Restart in place | `docker compose restart` then `docker compose up -d --wait` (the second command waits for health) |
| Full reset (deletes all demo data) | `docker compose down -v` |
| Change the workflow | Edit it in the UI and export it to `n8n/workflows/order-status-reconciliation.json` (keep the id `OrderRecon000001`). Then run `docker compose stop n8n` and `docker compose up -d --wait`. |
| Schema change | `db/init/01_schema.sql` runs only on an empty volume. It is idempotent, so you can re-apply it with `docker compose exec -T postgres psql -U recon -d recon -f /docker-entrypoint-initdb.d/01_schema.sql` |

**How workflow import works.** The `n8n-import` service imports the workflow and the
credential only when one of them has changed. It stores a hash in the n8n volume to tell.

- If nothing changed, it exits immediately. This makes `up` and `restart` safe while n8n is running.
- If something changed while n8n is running, it refuses with a clear message instead of
  unpublishing the live webhook. Importing into a running n8n unpublishes the workflow, which
  was observed in testing.
- The repository file is the source of truth. Changes made only in the UI are overwritten on the
  next import.

### Demo-only settings

These values are acceptable on localhost only:

- `POSTGRES_PASSWORD`, `N8N_ENCRYPTION_KEY`, and the owner login `operator@example.com / DemoOperator1`.
- HTTP without TLS and the unauthenticated webhook.
- The carrier `/admin` endpoints.
- The shared database superuser used by n8n.

All of them can be overridden in `.env` (see `.env.example`). All published ports are bound to
`127.0.0.1`.

### Tested versions

These versions are pinned in `compose.yaml`, `api/Dockerfile` and `api/requirements*.txt`:

- n8n `2.49.7`, PostgreSQL `17.12-alpine`, Python `3.13.18-slim`
- FastAPI `0.165.0`, Starlette `1.10.0`, Pydantic `2.14.4`, Uvicorn `0.54.0`, psycopg `3.3.9`, pytest `9.2.0`
  (all transitive Python packages are pinned too; `api/requirements*.txt` is the `pip freeze` of the built images)
- Docker Engine `29.9.3`, Compose `v5.7.1`, Windows 11 Pro, Windows PowerShell 5.1

## Known limitations

- **Malformed JSON** is rejected by n8n's own body parser with **422**
  (`{"code":422,"message":"Failed to parse request body"}`). This happens before the workflow
  runs, so the response does not use the `INVALID_EVENT` envelope. The carrier is still not called.
- **Carrier container stopped:** the lookup times out (Docker DNS does not answer within 3 s), so
  the outcome is `CARRIER_TIMEOUT` (504), not 502. The non-timeout transport branch (for
  example, connection refused → 502) exists in the workflow but has not been triggered in testing.
- **PostgreSQL stopped:** observed **503 STORAGE_UNAVAILABLE** in about 4 s
  (`"detail": "Host not found"`). The PostgreSQL node's connection timeout is 30 s, so other
  network failures could take up to that long.
- Each stack start sends one `INVALID_EVENT` readiness probe to the webhook (`n8n-setup`). It
  shows up in n8n Executions; nothing is stored and the carrier is not called.
- The carrier simulator's request counters and injected faults are kept in memory. They reset
  when `carrier-api` restarts.
- n8n runs in regular single-process mode with SQLite for its own data. Queue mode and an
  external n8n database are out of scope.

## Repository layout

```text
compose.yaml                 all services, healthchecks, pinned images
api/                         FastAPI carrier simulator + results API (one image, two services)
n8n/workflows/               importable workflow export (no secrets; credential referenced by id)
n8n/bootstrap/               import.sh (credential + workflow + publish), setup.mjs (owner + readiness)
db/init/01_schema.sql        tables, constraints, atomic write function
fixtures/                    synthetic carrier answers and sample store events
scripts/                     up.ps1, demo.ps1, restart-check.ps1
tests/                       Python unit + database tests (tests/e2e explains the e2e script)
docs/                        architecture, video script, workflow screenshot
```
