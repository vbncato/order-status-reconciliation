"""Local carrier API simulator (synthetic data only).

Normal lookups are answered from fixtures/carrier/shipments.json.
Faults can be injected per tracking ID through the /admin endpoints so the demo can
show a timeout and a recovery on the same event without any external service.
Request counters prove whether the carrier was called at all.
"""

from __future__ import annotations

import asyncio
import json
import logging
import os
import threading
from collections import Counter
from datetime import UTC, datetime
from pathlib import Path
from typing import Any, Literal

from fastapi import FastAPI
from fastapi.responses import JSONResponse, PlainTextResponse, Response
from pydantic import BaseModel

log = logging.getLogger("carrier")
logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(name)s %(message)s")

FIXTURES_PATH = Path(os.environ.get("CARRIER_FIXTURES", "/srv/fixtures/carrier/shipments.json"))
# How long a "timeout" fault keeps the connection open. Must exceed the n8n HTTP timeout.
TIMEOUT_FAULT_SECONDS = float(os.environ.get("CARRIER_TIMEOUT_FAULT_SECONDS", "10"))

FaultMode = Literal["timeout", "http_500", "http_503", "malformed"]


class Fault(BaseModel):
    mode: FaultMode


def load_fixtures(path: Path = FIXTURES_PATH) -> dict[str, dict[str, Any]]:
    data = json.loads(path.read_text(encoding="utf-8"))
    return {k: v for k, v in data.items() if not k.startswith("_")}


class CarrierState:
    """In-memory simulator state. Resets on container restart (faults clear = carrier recovers)."""

    def __init__(self, fixtures: dict[str, dict[str, Any]]) -> None:
        self.fixtures = fixtures
        self.faults: dict[str, str] = {}
        self.requests: Counter[str] = Counter()
        self._lock = threading.Lock()

    def count(self, tracking_id: str) -> int:
        with self._lock:
            self.requests[tracking_id] += 1
            return self.requests[tracking_id]


def create_app(fixtures: dict[str, dict[str, Any]] | None = None) -> FastAPI:
    state = CarrierState(fixtures if fixtures is not None else load_fixtures())
    app = FastAPI(title="Carrier API simulator (synthetic)", version="1.0.0")
    app.state.carrier = state

    @app.get("/health")
    def health() -> dict[str, Any]:
        return {"status": "ok", "fixtures": len(state.fixtures)}

    @app.get("/v1/shipments/{tracking_id}")
    async def get_shipment(tracking_id: str) -> Response:
        n = state.count(tracking_id)
        fixture = state.fixtures.get(tracking_id)
        behavior = state.faults.get(tracking_id) or (fixture or {}).get("behavior")
        log.info("lookup tracking_id=%s request_no=%d behavior=%s", tracking_id, n, behavior or "normal")

        if behavior == "timeout":
            await asyncio.sleep(TIMEOUT_FAULT_SECONDS)
            # Answer arrives far too late; the integration should have given up already.
        elif behavior == "http_500":
            return JSONResponse({"error": "internal_error", "message": "Simulated carrier failure"}, status_code=500)
        elif behavior == "http_503":
            return JSONResponse({"error": "unavailable", "message": "Simulated carrier outage"}, status_code=503)
        elif behavior == "malformed":
            return PlainTextResponse("<html><body>502 Bad Gateway (simulated)</body></html>", media_type="text/html")

        if fixture is None:
            return JSONResponse({"error": "not_found", "tracking_id": tracking_id}, status_code=404)

        delay_ms = int(fixture.get("delay_ms", 0))
        if delay_ms:
            await asyncio.sleep(delay_ms / 1000)

        return JSONResponse(
            {
                "tracking_id": tracking_id,
                "status": fixture["status"],
                "carrier": "DemoParcel (synthetic)",
                "updated_at": datetime.now(UTC).isoformat(timespec="seconds"),
            }
        )

    @app.get("/admin/faults")
    def list_faults() -> dict[str, str]:
        return dict(state.faults)

    @app.put("/admin/faults/{tracking_id}")
    def set_fault(tracking_id: str, fault: Fault) -> dict[str, str]:
        state.faults[tracking_id] = fault.mode
        log.warning("fault injected tracking_id=%s mode=%s", tracking_id, fault.mode)
        return {"tracking_id": tracking_id, "mode": fault.mode}

    @app.delete("/admin/faults/{tracking_id}")
    def clear_fault(tracking_id: str) -> dict[str, Any]:
        removed = state.faults.pop(tracking_id, None)
        log.warning("fault cleared tracking_id=%s (was %s)", tracking_id, removed)
        return {"tracking_id": tracking_id, "cleared": removed is not None}

    @app.get("/admin/requests")
    def all_requests() -> dict[str, Any]:
        return {"total": sum(state.requests.values()), "by_tracking_id": dict(state.requests)}

    @app.get("/admin/requests/{tracking_id}")
    def requests_for(tracking_id: str) -> dict[str, Any]:
        return {"tracking_id": tracking_id, "count": state.requests.get(tracking_id, 0)}

    @app.get("/admin/fixtures")
    def fixtures_view() -> dict[str, Any]:
        return state.fixtures

    return app
