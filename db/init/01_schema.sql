-- Order Status Reconciliation: schema, constraints and the atomic write function.
-- Applied automatically by the postgres image on the first start of an empty volume.
-- All data handled by this schema is synthetic demo data.

CREATE SCHEMA IF NOT EXISTS recon;

-- One row per successfully reconciled store event.
-- event_id uniqueness is enforced by PostgreSQL, not by application code.
CREATE TABLE IF NOT EXISTS recon.reconciliations (
    id                  bigserial PRIMARY KEY,
    event_id            text        NOT NULL,
    order_id            text        NOT NULL,
    tracking_id         text        NOT NULL,
    store_status_raw    text        NOT NULL,
    store_status        text        NOT NULL,
    carrier_status_raw  text        NOT NULL,
    carrier_status      text        NOT NULL,
    outcome             text        NOT NULL,
    n8n_execution_id    text,
    processed_at        timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT reconciliations_event_id_key UNIQUE (event_id),
    CONSTRAINT reconciliations_outcome_chk CHECK (outcome IN ('MATCH', 'MISMATCH')),
    CONSTRAINT reconciliations_outcome_consistent_chk CHECK (
        (outcome = 'MATCH'    AND store_status =  carrier_status) OR
        (outcome = 'MISMATCH' AND store_status <> carrier_status)
    ),
    CONSTRAINT reconciliations_known_status_chk CHECK (
        store_status   IN ('processing', 'shipped', 'delivered', 'cancelled', 'returned') AND
        carrier_status IN ('processing', 'shipped', 'delivered', 'cancelled', 'returned')
    )
);

-- Operator notification record. In this demo the notification IS this row;
-- nothing is sent to Slack or e-mail. At most one alert per event.
CREATE TABLE IF NOT EXISTS recon.operator_alerts (
    id                  bigserial PRIMARY KEY,
    reconciliation_id   bigint      NOT NULL REFERENCES recon.reconciliations (id),
    event_id            text        NOT NULL REFERENCES recon.reconciliations (event_id),
    order_id            text        NOT NULL,
    tracking_id         text        NOT NULL,
    store_status        text        NOT NULL,
    carrier_status      text        NOT NULL,
    message             text        NOT NULL,
    created_at          timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT operator_alerts_event_id_key UNIQUE (event_id),
    CONSTRAINT operator_alerts_reconciliation_id_key UNIQUE (reconciliation_id)
);

-- Audit log of carrier failures (timeout / error). Not unique: an event may fail
-- several times before it succeeds. Rows here never block a later re-delivery.
CREATE TABLE IF NOT EXISTS recon.carrier_failures (
    id                  bigserial PRIMARY KEY,
    event_id            text        NOT NULL,
    order_id            text        NOT NULL,
    tracking_id         text        NOT NULL,
    outcome             text        NOT NULL,
    http_status         integer     NOT NULL,
    detail              text        NOT NULL,
    n8n_execution_id    text,
    created_at          timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT carrier_failures_outcome_chk CHECK (outcome IN ('CARRIER_TIMEOUT', 'CARRIER_ERROR'))
);

CREATE INDEX IF NOT EXISTS carrier_failures_event_id_idx ON recon.carrier_failures (event_id);

-- JSON view of a stored reconciliation together with its alert (if any).
CREATE OR REPLACE FUNCTION recon.reconciliation_json(p_event_id text)
RETURNS jsonb
LANGUAGE sql
STABLE
AS $$
    SELECT jsonb_build_object(
        'reconciliation_id', r.id,
        'event_id',          r.event_id,
        'order_id',          r.order_id,
        'tracking_id',       r.tracking_id,
        'outcome',           r.outcome,
        'store_status',      jsonb_build_object('raw', r.store_status_raw,   'normalized', r.store_status),
        'carrier_status',    jsonb_build_object('raw', r.carrier_status_raw, 'normalized', r.carrier_status),
        'processed_at',      r.processed_at,
        'alert', CASE WHEN a.id IS NULL THEN NULL ELSE jsonb_build_object(
            'alert_id',       a.id,
            'event_id',       a.event_id,
            'order_id',       a.order_id,
            'store_status',   a.store_status,
            'carrier_status', a.carrier_status,
            'message',        a.message,
            'created_at',     a.created_at
        ) END
    )
    FROM recon.reconciliations r
    LEFT JOIN recon.operator_alerts a ON a.event_id = r.event_id
    WHERE r.event_id = p_event_id;
$$;

-- Classify an incoming event against an already stored one.
-- Significant fields: order_id, tracking_id, store_status (as received, lower-cased).
-- Returns {"status": "new"} when nothing is stored for the event_id.
CREATE OR REPLACE FUNCTION recon.find_event(p_event jsonb)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
AS $$
DECLARE
    r recon.reconciliations%ROWTYPE;
    diff text[] := ARRAY[]::text[];
BEGIN
    SELECT * INTO r FROM recon.reconciliations WHERE event_id = p_event->>'event_id';
    IF NOT FOUND THEN
        RETURN jsonb_build_object('status', 'new');
    END IF;

    IF r.order_id         IS DISTINCT FROM p_event->>'order_id'         THEN diff := array_append(diff, 'order_id'); END IF;
    IF r.tracking_id      IS DISTINCT FROM p_event->>'tracking_id'      THEN diff := array_append(diff, 'tracking_id'); END IF;
    IF r.store_status_raw IS DISTINCT FROM p_event->>'store_status_raw' THEN diff := array_append(diff, 'store_status'); END IF;

    RETURN jsonb_build_object(
        'status',            CASE WHEN cardinality(diff) = 0 THEN 'duplicate' ELSE 'conflict' END,
        'conflicting_fields', to_jsonb(diff),
        'original',          recon.reconciliation_json(r.event_id)
    );
END;
$$;

-- The single write path used by the n8n workflow.
-- One function call = one statement = one transaction: the reconciliation row and the
-- operator alert are committed together or not at all.
-- Concurrency: two sessions inserting the same event_id serialize on the unique index.
-- The loser's INSERT ... ON CONFLICT DO NOTHING inserts nothing; the following SELECT
-- (a new statement under READ COMMITTED) sees the winner's committed row, so the loser
-- reports duplicate/conflict against the first completed processing.
CREATE OR REPLACE FUNCTION recon.record_reconciliation(p_event jsonb)
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE
AS $$
DECLARE
    v_id      bigint;
    v_outcome text := p_event->>'outcome';
    existing  jsonb;
BEGIN
    INSERT INTO recon.reconciliations (
        event_id, order_id, tracking_id,
        store_status_raw, store_status,
        carrier_status_raw, carrier_status,
        outcome, n8n_execution_id
    ) VALUES (
        p_event->>'event_id', p_event->>'order_id', p_event->>'tracking_id',
        p_event->>'store_status_raw', p_event->>'store_status',
        p_event->>'carrier_status_raw', p_event->>'carrier_status',
        v_outcome, p_event->>'n8n_execution_id'
    )
    ON CONFLICT (event_id) DO NOTHING
    RETURNING id INTO v_id;

    IF v_id IS NOT NULL THEN
        IF v_outcome = 'MISMATCH' THEN
            INSERT INTO recon.operator_alerts (
                reconciliation_id, event_id, order_id, tracking_id,
                store_status, carrier_status, message
            ) VALUES (
                v_id, p_event->>'event_id', p_event->>'order_id', p_event->>'tracking_id',
                p_event->>'store_status', p_event->>'carrier_status',
                format('Order %s: store says "%s" but carrier says "%s" (tracking %s, event %s)',
                       p_event->>'order_id', p_event->>'store_status', p_event->>'carrier_status',
                       p_event->>'tracking_id', p_event->>'event_id')
            );
        END IF;
        RETURN jsonb_build_object(
            'status', 'inserted',
            'conflicting_fields', '[]'::jsonb,
            'original', recon.reconciliation_json(p_event->>'event_id')
        );
    END IF;

    -- Lost the race (or a sequential duplicate slipped past the pre-check).
    existing := recon.find_event(p_event);
    RETURN existing;
END;
$$;

CREATE OR REPLACE FUNCTION recon.record_carrier_failure(p_event jsonb)
RETURNS jsonb
LANGUAGE sql
VOLATILE
AS $$
    INSERT INTO recon.carrier_failures (event_id, order_id, tracking_id, outcome, http_status, detail, n8n_execution_id)
    VALUES (p_event->>'event_id', p_event->>'order_id', p_event->>'tracking_id',
            p_event->>'outcome', (p_event->>'http_status')::int, p_event->>'detail', p_event->>'n8n_execution_id')
    RETURNING jsonb_build_object('failure_id', id, 'created_at', created_at);
$$;
