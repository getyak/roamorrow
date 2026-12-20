-- Companion data owned by the device: notes, routes and reminders.
-- The note text, the route payload and the reminder title/note are encrypted at
-- rest with AES-GCM and bound to the owner through the AAD. Only the row
-- identity, the ordering timestamps and the reminder status stay in clear, so
-- the server can page and filter without decrypting.

CREATE TABLE IF NOT EXISTS harness.companion_notes (
    owner_id   TEXT NOT NULL,
    id         TEXT NOT NULL,
    text_enc   BYTEA NOT NULL,
    tags       JSONB NOT NULL DEFAULT '[]'::jsonb,
    created_at TIMESTAMPTZ NOT NULL,
    updated_at TIMESTAMPTZ NOT NULL,
    PRIMARY KEY (owner_id, id)
);

CREATE INDEX IF NOT EXISTS companion_notes_recent
    ON harness.companion_notes (owner_id, updated_at DESC);

CREATE TABLE IF NOT EXISTS harness.companion_routes (
    owner_id    TEXT NOT NULL,
    id          TEXT NOT NULL,
    payload_enc BYTEA NOT NULL,
    started_at  TIMESTAMPTZ NOT NULL,
    updated_at  TIMESTAMPTZ NOT NULL,
    PRIMARY KEY (owner_id, id)
);

CREATE INDEX IF NOT EXISTS companion_routes_recent
    ON harness.companion_routes (owner_id, started_at DESC);

CREATE TABLE IF NOT EXISTS harness.companion_reminders (
    owner_id   TEXT NOT NULL,
    id         TEXT NOT NULL,
    title_enc  BYTEA NOT NULL,
    note_enc   BYTEA,
    due_at     TIMESTAMPTZ,
    status     TEXT NOT NULL DEFAULT 'open' CHECK (status IN ('open','completed','cancelled')),
    created_at TIMESTAMPTZ NOT NULL,
    updated_at TIMESTAMPTZ NOT NULL,
    PRIMARY KEY (owner_id, id)
);

CREATE INDEX IF NOT EXISTS companion_reminders_open
    ON harness.companion_reminders (owner_id, due_at)
    WHERE status = 'open';

REVOKE ALL ON harness.companion_notes, harness.companion_routes, harness.companion_reminders FROM PUBLIC;
