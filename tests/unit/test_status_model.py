"""Consistency checks between the workflow's status maps, the fixtures and the DB constraints.

The status maps live in the n8n Code nodes (the workflow owns the integration). These tests read
them straight from the exported workflow JSON so the docs, fixtures and SQL cannot drift apart.
"""

import json
import re
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
WORKFLOW = ROOT / "n8n" / "workflows" / "order-status-reconciliation.json"
FIXTURES = ROOT / "fixtures" / "carrier" / "shipments.json"
SCHEMA = ROOT / "db" / "init" / "01_schema.sql"


def _code(node_name: str) -> str:
    wf = json.loads(WORKFLOW.read_text(encoding="utf-8"))
    return next(n["parameters"]["jsCode"] for n in wf["nodes"] if n["name"] == node_name)


def _js_map(code: str, const: str) -> dict[str, str]:
    body = re.search(const + r" = \{(.*?)\};", code, re.S).group(1)
    return dict(re.findall(r"(\w+): '(\w+)'", body))


@pytest.fixture(scope="module")
def canonical() -> set[str]:
    m = re.search(r"store_status\s+IN \(([^)]*)\)", SCHEMA.read_text(encoding="utf-8"))
    return set(re.findall(r"'(\w+)'", m.group(1)))


@pytest.fixture(scope="module")
def store_map():
    return _js_map(_code("Validate & normalize event"), "STORE_STATUS_MAP")


@pytest.fixture(scope="module")
def carrier_map():
    return _js_map(_code("Normalize & compare statuses"), "CARRIER_STATUS_MAP")


def test_canonical_model(canonical):
    assert canonical == {"processing", "shipped", "delivered", "cancelled", "returned"}


def test_store_map_targets_only_canonical_statuses(store_map, canonical):
    assert store_map, "store map not found in workflow"
    assert set(store_map.values()) <= canonical


def test_carrier_map_targets_only_canonical_statuses(carrier_map, canonical):
    assert carrier_map, "carrier map not found in workflow"
    assert set(carrier_map.values()) <= canonical


def test_every_canonical_status_is_reachable_from_both_sides(store_map, carrier_map, canonical):
    assert set(store_map.values()) == canonical
    assert set(carrier_map.values()) == canonical


def test_fixtures_use_known_statuses_except_the_deliberate_unknown(carrier_map):
    data = json.loads(FIXTURES.read_text(encoding="utf-8"))
    fixtures = {k: v for k, v in data.items() if not k.startswith("_")}
    unknown = {k for k, v in fixtures.items() if v["status"] not in carrier_map}
    assert unknown == {"TRK-007"}, "only TRK-007 should carry an unknown carrier status"


def test_lookups_use_own_properties_only():
    # In JS, "constructor" in {} is true, so lookups must use Object.hasOwn, not the `in` operator.
    for name in ("Validate & normalize event", "Normalize & compare statuses"):
        assert "Object.hasOwn(" in _code(name)
