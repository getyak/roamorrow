-- Companion conversations, messages and runs. The device no longer owns the
-- agent loop: it submits a turn, polls the run, and answers device tool calls.
-- Every user-authored or model-authored byte is encrypted at rest; the
-- checkpoint carries the model-facing transcript and pending device tool call.

CREATE TABLE IF NOT EXISTS harness.companion_conversations (
    owner_id         TEXT NOT NULL,
    conversation_id  UUID NOT NULL,
    created_at       TIMESTAMPTZ NOT NULL,
    updated_at       TIMESTAMPTZ NOT NULL,
    PRIMARY KEY (owner_id, conversation_id)
);

CREATE TABLE IF NOT EXISTS harness.companion_messages (
    owner_id         TEXT NOT NULL,
    conversation_id  UUID NOT NULL,
    id               UUID NOT NULL,
    role             TEXT NOT NULL CHECK (role IN ('user','assistant')),
    text_enc         BYTEA NOT NULL,
    context_enc      BYTEA,
    created_at       TIMESTAMPTZ NOT NULL,
    PRIMARY KEY (owner_id, conversation_id, id)
);

CREATE INDEX IF NOT EXISTS companion_messages_recent
    ON harness.companion_messages (owner_id, conversation_id, created_at DESC, id DESC);

CREATE TABLE IF NOT EXISTS harness.companion_runs (
    owner_id         TEXT NOT NULL,
    conversation_id  UUID NOT NULL,
    id               UUID NOT NULL,
    message_id       UUID NOT NULL,
    status           TEXT NOT NULL CHECK (status IN ('queued','running','waiting','completed','partial','failed','cancelled')),
    phase            TEXT NOT NULL CHECK (phase IN ('queued','planning','tools','waiting','synthesizing','finished')),
    failure          TEXT NOT NULL DEFAULT '',
    model_rounds     INTEGER NOT NULL DEFAULT 0 CHECK (model_rounds >= 0),
    tool_calls       INTEGER NOT NULL DEFAULT 0 CHECK (tool_calls >= 0),
    checkpoint_enc   BYTEA,
    result_enc       BYTEA,
    attempts         INTEGER NOT NULL DEFAULT 0 CHECK (attempts >= 0),
    lease_until      TIMESTAMPTZ,
    created_at       TIMESTAMPTZ NOT NULL,
    updated_at       TIMESTAMPTZ NOT NULL,
    expires_at       TIMESTAMPTZ NOT NULL,
    PRIMARY KEY (owner_id, conversation_id, id)
);

CREATE INDEX IF NOT EXISTS companion_runs_queue
    ON harness.companion_runs (created_at, owner_id)
    WHERE status IN ('queued','running');

CREATE INDEX IF NOT EXISTS companion_runs_expiration
    ON harness.companion_runs (expires_at);

CREATE INDEX IF NOT EXISTS companion_runs_message
    ON harness.companion_runs (owner_id, conversation_id, message_id);

REVOKE ALL ON harness.companion_conversations, harness.companion_messages, harness.companion_runs FROM PUBLIC;
