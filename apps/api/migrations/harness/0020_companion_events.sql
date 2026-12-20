-- Companion events. The device uploads coarse journey signals (walking,
-- staying, arrival, departure); the server decides when a signal becomes a
-- user-visible event, deduplicates it and keeps a daily budget.
--
-- Nothing a traveler would recognize is stored in clear text: the signal
-- payload and the event content are sealed with the owner bound through the
-- AAD, and the dedupe key is a keyed digest of the natural key, so a place
-- name never appears in the table. Only the row identity, the kind, the
-- ordering timestamps and the acknowledgement stay queryable.

CREATE TABLE IF NOT EXISTS harness.companion_signals (
    owner_id       TEXT NOT NULL,
    id             UUID NOT NULL,
    kind           TEXT NOT NULL CHECK (kind IN ('walking','staying','arrival','departure')),
    payload_enc    BYTEA NOT NULL,
    started_at     TIMESTAMPTZ NOT NULL,
    ended_at       TIMESTAMPTZ,
    dwell_seconds  INTEGER NOT NULL DEFAULT 0 CHECK (dwell_seconds >= 0),
    created_at     TIMESTAMPTZ NOT NULL,
    PRIMARY KEY (owner_id, id)
);

CREATE INDEX IF NOT EXISTS companion_signals_recent
    ON harness.companion_signals (owner_id, started_at DESC);

CREATE TABLE IF NOT EXISTS harness.companion_events (
    owner_id         TEXT NOT NULL,
    id               UUID NOT NULL,
    type             TEXT NOT NULL CHECK (type IN ('walking','stay')),
    content_enc      BYTEA NOT NULL,
    dedupe_key       TEXT NOT NULL,
    created_at       TIMESTAMPTZ NOT NULL,
    acknowledged_at  TIMESTAMPTZ,
    PRIMARY KEY (owner_id, id)
);

CREATE UNIQUE INDEX IF NOT EXISTS companion_events_dedupe
    ON harness.companion_events (owner_id, dedupe_key);

CREATE INDEX IF NOT EXISTS companion_events_pending
    ON harness.companion_events (owner_id, created_at DESC)
    WHERE acknowledged_at IS NULL;

REVOKE ALL ON harness.companion_signals, harness.companion_events FROM PUBLIC;
