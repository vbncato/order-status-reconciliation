"""Read-only results API for the demo.

Exposes what the n8n workflow stored in PostgreSQL: reconciliations, operator alerts
and carrier failures. The operator alert in this demo is the row in recon.operator_alerts;
nothing is delivered to Slack or e-mail.
"""

from __future__ import annotations

import os
from collections.abc import Iterator
from contextlib import contextmanager
from typing import Any

import psycopg
from fastapi import FastAPI, Query
from fastapi.responses import JSONResponse
from psycopg.rows import dict_row

DATABASE_URL = os.environ.get("DATABASE_URL", "postgresql://recon:recon@postgres:5432/recon")


@contextmanager
def connect() -> Iterator[psycopg.Connection[dict[str, Any]]]:
    with psycopg.connect(DATABASE_URL, row_factory=dict_row, connect_timeout=5) as conn:
        conn.read_only = True
        yield conn


def _prefix(p: str | None) -> str:
    # LIKE prefix with escaping of wildcard characters.
    if not p:
        return "%"
    return p.replace("\\", "\\\\").replace("%", "\\%").replace("_", "\\_") + "%"


def create_app() -> FastAPI:
    app = FastAPI(title="Order Status Reconciliation - results API (demo)", version="1.0.0")

    @app.get("/health")
    def health() -> JSONResponse:
        try:
            with connect() as conn:
                conn.execute("SELECT 1 FROM recon.reconciliations LIMIT 1")
        except Exception as exc:  # noqa: BLE001 - health endpoint reports any failure
            return JSONResponse({"status": "error", "detail": str(exc)}, status_code=503)
        return JSONResponse({"status": "ok"})

    @app.get("/api/alerts")
    def alerts(
        event_prefix: str | None = Query(None, description="Filter by event_id prefix, e.g. a demo run id"),
        limit: int = Query(50, ge=1, le=500),
    ) -> dict[str, Any]:
        with connect() as conn:
            rows = conn.execute(
                """SELECT id AS alert_id, event_id, order_id, tracking_id, store_status, carrier_status,
                          message, created_at
                   FROM recon.operator_alerts WHERE event_id LIKE %s
                   ORDER BY id DESC LIMIT %s""",
                (_prefix(event_prefix), limit),
            ).fetchall()
        return {"count": len(rows), "alerts": rows}

    @app.get("/api/reconciliations")
    def reconciliations(
        event_prefix: str | None = Query(None),
        limit: int = Query(50, ge=1, le=500),
    ) -> dict[str, Any]:
        with connect() as conn:
            rows = conn.execute(
                """SELECT r.id AS reconciliation_id, r.event_id, r.order_id, r.tracking_id, r.outcome,
                          r.store_status_raw, r.store_status, r.carrier_status_raw, r.carrier_status,
                          r.processed_at, a.id AS alert_id
                   FROM recon.reconciliations r
                   LEFT JOIN recon.operator_alerts a ON a.event_id = r.event_id
                   WHERE r.event_id LIKE %s ORDER BY r.id DESC LIMIT %s""",
                (_prefix(event_prefix), limit),
            ).fetchall()
        return {"count": len(rows), "reconciliations": rows}

    @app.get("/api/failures")
    def failures(
        event_prefix: str | None = Query(None),
        limit: int = Query(50, ge=1, le=500),
    ) -> dict[str, Any]:
        with connect() as conn:
            rows = conn.execute(
                """SELECT id AS failure_id, event_id, order_id, tracking_id, outcome, http_status, detail, created_at
                   FROM recon.carrier_failures WHERE event_id LIKE %s ORDER BY id DESC LIMIT %s""",
                (_prefix(event_prefix), limit),
            ).fetchall()
        return {"count": len(rows), "failures": rows}

    @app.get("/api/events/{event_id}")
    def event(event_id: str) -> dict[str, Any]:
        """Everything stored for one event, plus raw row counts (proof of no duplicates)."""
        with connect() as conn:
            rec = conn.execute("SELECT recon.reconciliation_json(%s) AS r", (event_id,)).fetchone()
            counts = conn.execute(
                """SELECT
                     (SELECT count(*) FROM recon.reconciliations WHERE event_id = %(e)s) AS reconciliations,
                     (SELECT count(*) FROM recon.operator_alerts  WHERE event_id = %(e)s) AS alerts,
                     (SELECT count(*) FROM recon.carrier_failures WHERE event_id = %(e)s) AS carrier_failures""",
                {"e": event_id},
            ).fetchone()
            fails = conn.execute(
                """SELECT id AS failure_id, outcome, http_status, detail, created_at
                   FROM recon.carrier_failures WHERE event_id = %s ORDER BY id""",
                (event_id,),
            ).fetchall()
        return {
            "event_id": event_id,
            "counts": counts,
            "reconciliation": rec["r"] if rec else None,
            "carrier_failures": fails,
        }

    @app.get("/api/summary")
    def summary(event_prefix: str | None = Query(None)) -> dict[str, Any]:
        p = _prefix(event_prefix)
        with connect() as conn:
            row = conn.execute(
                """SELECT
                     (SELECT count(*) FROM recon.reconciliations WHERE event_id LIKE %(p)s AND outcome = 'MATCH')    AS match,
                     (SELECT count(*) FROM recon.reconciliations WHERE event_id LIKE %(p)s AND outcome = 'MISMATCH') AS mismatch,
                     (SELECT count(*) FROM recon.operator_alerts  WHERE event_id LIKE %(p)s) AS alerts,
                     (SELECT count(*) FROM recon.carrier_failures WHERE event_id LIKE %(p)s) AS carrier_failures""",
                {"p": p},
            ).fetchone()
        return {"event_prefix": event_prefix, **(row or {})}

    return app
