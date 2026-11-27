"""Tests of the PostgreSQL write path against a real, throw-away database.

Run inside Compose:  docker compose --profile test run --rm tests
The module creates a fresh database, applies db/init/01_schema.sql and drops it afterwards,
so the demo database is never touched.
"""

import os
import threading
import uuid
from pathlib import Path

import psycopg
import pytest
from psycopg.types.json import Jsonb

ADMIN_URL = os.environ.get("TEST_DATABASE_ADMIN_URL")
SCHEMA = Path(__file__).resolve().parents[2] / "db" / "init" / "01_schema.sql"

pytestmark = pytest.mark.skipif(not ADMIN_URL, reason="TEST_DATABASE_ADMIN_URL not set (run via docker compose)")


@pytest.fixture(scope="module")
def db_url():
    name = f"recon_test_{uuid.uuid4().hex[:8]}"
    with psycopg.connect(ADMIN_URL, autocommit=True) as admin:
        admin.execute(f'CREATE DATABASE "{name}"')
    url = ADMIN_URL.rsplit("/", 1)[0] + "/" + name
    with psycopg.connect(url, autocommit=True) as conn:
        conn.execute(SCHEMA.read_text(encoding="utf-8"))
    yield url
    with psycopg.connect(ADMIN_URL, autocommit=True) as admin:
        admin.execute(f'DROP DATABASE "{name}" WITH (FORCE)')


def event(eid, outcome="MISMATCH", store="shipped", carrier="delivered", **kw):
    e = {
        "event_id": eid,
        "order_id": "ORD-T",
        "tracking_id": "TRK-T",
        "store_status_raw": store,
        "store_status": store,
        "carrier_status_raw": carrier.upper(),
        "carrier_status": carrier,
        "outcome": outcome,
        "n8n_execution_id": "test",
    }
    e.update(kw)
    return e


def record(url, e):
    with psycopg.connect(url, autocommit=True) as c:
        return c.execute("SELECT recon.record_reconciliation(%s)", (Jsonb(e),)).fetchone()[0]


def counts(url, eid):
    with psycopg.connect(url) as c:
        return c.execute(
            "SELECT (SELECT count(*) FROM recon.reconciliations WHERE event_id = %s),"
            "       (SELECT count(*) FROM recon.operator_alerts WHERE event_id = %s)",
            (eid, eid),
        ).fetchone()


def test_match_stores_result_without_alert(db_url):
    r = record(db_url, event("m-1", outcome="MATCH", carrier="shipped"))
    assert r["status"] == "inserted" and r["original"]["alert"] is None
    assert counts(db_url, "m-1") == (1, 0)


def test_mismatch_stores_result_and_alert_together(db_url):
    r = record(db_url, event("mm-1"))
    alert = r["original"]["alert"]
    assert r["status"] == "inserted"
    assert alert["store_status"] == "shipped" and alert["carrier_status"] == "delivered"
    assert alert["event_id"] == "mm-1" and alert["created_at"]
    assert counts(db_url, "mm-1") == (1, 1)


def test_sequential_duplicate_returns_original_and_adds_nothing(db_url):
    first = record(db_url, event("d-1"))
    second = record(db_url, event("d-1"))
    assert second["status"] == "duplicate"
    assert second["original"]["alert"]["alert_id"] == first["original"]["alert"]["alert_id"]
    assert counts(db_url, "d-1") == (1, 1)


def test_conflict_keeps_original_and_names_fields(db_url):
    record(db_url, event("c-1"))
    r = record(db_url, event("c-1", store="delivered", outcome="MATCH", order_id="ORD-OTHER"))
    assert r["status"] == "conflict"
    assert set(r["conflicting_fields"]) == {"order_id", "store_status"}
    assert r["original"]["store_status"]["raw"] == "shipped"
    assert counts(db_url, "c-1") == (1, 1)


def test_find_event_classifies_new_duplicate_conflict(db_url):
    record(db_url, event("f-1"))
    with psycopg.connect(db_url) as c:
        q = "SELECT recon.find_event(%s)"
        assert c.execute(q, (Jsonb(event("f-nope")),)).fetchone()[0]["status"] == "new"
        assert c.execute(q, (Jsonb(event("f-1")),)).fetchone()[0]["status"] == "duplicate"
        assert c.execute(q, (Jsonb(event("f-1", tracking_id="X")),)).fetchone()[0]["status"] == "conflict"


@pytest.mark.parametrize("payloads", ["same", "conflicting"])
def test_concurrent_writers_produce_exactly_one_result_and_alert(db_url, payloads):
    eid = f"race-{payloads}"
    n = 8
    barrier = threading.Barrier(n)
    results = [None] * n
    errors = []

    def worker(i):
        try:
            if payloads == "same" or i % 2 == 0:
                e = event(eid)
            else:
                e = event(eid, store="returned", carrier="delivered")
            with psycopg.connect(db_url, autocommit=True) as c:
                barrier.wait()
                results[i] = c.execute("SELECT recon.record_reconciliation(%s)", (Jsonb(e),)).fetchone()[0]
        except Exception as exc:  # noqa: BLE001 - surfaced by the assertion below
            errors.append(exc)

    threads = [threading.Thread(target=worker, args=(i,)) for i in range(n)]
    for t in threads:
        t.start()
    for t in threads:
        t.join()

    assert not errors
    statuses = [r["status"] for r in results]
    assert statuses.count("inserted") == 1
    assert counts(db_url, eid) == (1, 1)
    # Every loser sees the winner's committed row (no empty answers under READ COMMITTED).
    winner_id = next(r for r in results if r["status"] == "inserted")["original"]["reconciliation_id"]
    assert all(r["original"]["reconciliation_id"] == winner_id for r in results)
    if payloads == "same":
        assert set(statuses) == {"inserted", "duplicate"}


def test_alert_failure_rolls_back_the_result(db_url):
    # The result row is inserted first. Make the *alert* insert fail (test-only trigger) and
    # check that the already inserted result row is rolled back with it.
    with psycopg.connect(db_url, autocommit=True) as c:
        c.execute(
            """CREATE FUNCTION pg_temp_fail_alert() RETURNS trigger LANGUAGE plpgsql AS $$
               BEGIN IF NEW.event_id = 'atomic-1' THEN RAISE EXCEPTION 'simulated alert failure'; END IF;
               RETURN NEW; END $$;
               CREATE TRIGGER fail_alert BEFORE INSERT ON recon.operator_alerts
               FOR EACH ROW EXECUTE FUNCTION pg_temp_fail_alert();"""
        )
    try:
        with pytest.raises(psycopg.errors.RaiseException, match="simulated alert failure"):
            record(db_url, event("atomic-1"))
        assert counts(db_url, "atomic-1") == (0, 0)
    finally:
        with psycopg.connect(db_url, autocommit=True) as c:
            c.execute("DROP TRIGGER fail_alert ON recon.operator_alerts; DROP FUNCTION pg_temp_fail_alert();")


def test_outcome_must_match_statuses(db_url):
    with pytest.raises(psycopg.errors.CheckViolation):
        record(db_url, event("bad-1", outcome="MATCH"))  # shipped vs delivered is not a match


def test_unknown_normalized_status_is_rejected(db_url):
    with pytest.raises(psycopg.errors.CheckViolation):
        record(db_url, event("bad-2", carrier="unknown", outcome="MISMATCH"))


def test_carrier_failure_does_not_block_a_later_success(db_url):
    failure = {**event("retry-1"), "outcome": "CARRIER_TIMEOUT", "http_status": 504, "detail": "t"}
    with psycopg.connect(db_url, autocommit=True) as c:
        c.execute("SELECT recon.record_carrier_failure(%s)", (Jsonb(failure),))
    assert record(db_url, event("retry-1"))["status"] == "inserted"
