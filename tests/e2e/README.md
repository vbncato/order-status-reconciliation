# End-to-end checks

The end-to-end suite is `scripts/demo.ps1`. It sends real HTTP requests to the n8n production
webhook started by Docker Compose and verifies every outcome in PostgreSQL (through the results
API) and in the carrier simulator's request counters. It exits with code 1 if any check fails.

`scripts/restart-check.ps1` covers the restart scenario: stored results survive
`docker compose down` / `up` and a replay stays idempotent.
