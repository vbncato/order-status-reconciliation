#!/bin/sh
# One-shot import run by the `n8n-import` service before n8n starts.
# 1. Builds the PostgreSQL credential from environment variables (no secret is stored in git).
# 2. Imports the workflow from n8n/workflows (the repository file is the source of truth).
# 3. Publishes (activates) the workflow so its production webhook is registered on start.
#
# The import only runs when the workflow file or the credential changed (hash stored in the
# n8n volume). Re-importing while n8n is running unpublishes the workflow in the running
# instance, so an unchanged stack is left alone and a changed one requires n8n to be stopped.
set -eu

WORKFLOW=/workflows/order-status-reconciliation.json
MARKER=/home/node/.n8n/recon-import.sha256
CRED_FILE="$(mktemp)"
trap 'rm -f "$CRED_FILE"' EXIT

node -e '
const fs = require("fs");
const e = process.env;
fs.writeFileSync(process.argv[1], JSON.stringify([{
  id: "ReconPostgres001",
  name: "Recon Postgres (demo)",
  type: "postgres",
  data: {
    host: e.RECON_DB_HOST, port: Number(e.RECON_DB_PORT), database: e.RECON_DB_NAME,
    user: e.RECON_DB_USER, password: e.RECON_DB_PASSWORD,
    ssl: "disable", allowUnauthorizedCerts: false, sshTunnel: false, maxConnections: 20
  }
}]));
' "$CRED_FILE"

HASH="$(cat "$WORKFLOW" "$CRED_FILE" | sha256sum | cut -d' ' -f1)"
if [ -f "$MARKER" ] && [ "$(cat "$MARKER")" = "$HASH" ]; then
  echo "[n8n-import] workflow and credential unchanged ($(echo "$HASH" | cut -c1-12)); nothing to import"
  exit 0
fi

if wget -q -T 2 -O /dev/null http://n8n:5678/healthz 2>/dev/null; then
  echo "[n8n-import] ERROR: the workflow or credential changed but n8n is running."
  echo "[n8n-import] Importing now would unpublish the live workflow. Run:"
  echo "[n8n-import]   docker compose stop n8n"
  echo "[n8n-import]   docker compose up -d --wait"
  exit 1
fi

echo "[n8n-import] importing credential 'Recon Postgres (demo)'"
n8n import:credentials --input="$CRED_FILE"

echo "[n8n-import] importing workflow"
n8n import:workflow --input="$WORKFLOW"

echo "[n8n-import] publishing workflow OrderRecon000001"
n8n publish:workflow --id=OrderRecon000001

echo "$HASH" > "$MARKER"
echo "[n8n-import] done"
