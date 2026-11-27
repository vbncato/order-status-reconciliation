"""Unit tests for the carrier simulator (no network, no Docker)."""

import time

import pytest
from fastapi.testclient import TestClient

from app import carrier

FIXTURES = {
    "TRK-A": {"status": "IN_TRANSIT"},
    "TRK-500": {"status": "IN_TRANSIT", "behavior": "http_500"},
    "TRK-HTML": {"status": "IN_TRANSIT", "behavior": "malformed"},
}


@pytest.fixture()
def client():
    return TestClient(carrier.create_app(dict(FIXTURES)))


def test_normal_lookup_returns_fixture_status(client):
    r = client.get("/v1/shipments/TRK-A")
    assert r.status_code == 200
    body = r.json()
    assert body["tracking_id"] == "TRK-A"
    assert body["status"] == "IN_TRANSIT"


def test_unknown_tracking_id_is_404(client):
    assert client.get("/v1/shipments/NOPE").status_code == 404


def test_http_500_fixture(client):
    assert client.get("/v1/shipments/TRK-500").status_code == 500


def test_malformed_fixture_returns_html_with_200(client):
    r = client.get("/v1/shipments/TRK-HTML")
    assert r.status_code == 200
    assert r.headers["content-type"].startswith("text/html")


def test_request_counter_counts_every_lookup_including_unknown_ids(client):
    client.get("/v1/shipments/TRK-A")
    client.get("/v1/shipments/TRK-A")
    client.get("/v1/shipments/NOPE")
    assert client.get("/admin/requests/TRK-A").json()["count"] == 2
    assert client.get("/admin/requests/NOPE").json()["count"] == 1
    assert client.get("/admin/requests/NEVER").json()["count"] == 0
    assert client.get("/admin/requests").json()["total"] == 3


def test_fault_injection_and_recovery(client):
    assert client.put("/admin/faults/TRK-A", json={"mode": "http_503"}).status_code == 200
    assert client.get("/v1/shipments/TRK-A").status_code == 503
    assert client.delete("/admin/faults/TRK-A").json()["cleared"] is True
    assert client.get("/v1/shipments/TRK-A").status_code == 200


def test_timeout_fault_holds_the_connection(client, monkeypatch):
    monkeypatch.setattr(carrier, "TIMEOUT_FAULT_SECONDS", 0.2)
    client.put("/admin/faults/TRK-A", json={"mode": "timeout"})
    t0 = time.perf_counter()
    client.get("/v1/shipments/TRK-A")
    assert time.perf_counter() - t0 >= 0.2


def test_invalid_fault_mode_is_rejected(client):
    assert client.put("/admin/faults/TRK-A", json={"mode": "explode"}).status_code == 422
