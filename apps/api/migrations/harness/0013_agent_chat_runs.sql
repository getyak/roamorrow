CREATE TABLE IF NOT EXISTS harness.agent_chat_runs (
    owner_id          TEXT NOT NULL,
    conversation_id   UUID NOT NULL,
    id                UUID NOT NULL,
    message_enc       BYTEA NOT NULL,
    checkpoint_enc    BYTEA,
    result_enc        BYTEA,
    profile_revision  TIMESTAMPTZ,
    google_epoch      BIGINT NOT NULL DEFAULT 0,
    google_account    BYTEA,
    google_scopes     JSONB NOT NULL DEFAULT '[]',
    status            TEXT NOT NULL CHECK (status IN ('queued','running','waiting','completed','partial','failed','cancelled')),
    phase             TEXT NOT NULL CHECK (phase IN ('queued','planning','reading','synthesizing','waiting','finished')),
    failure           TEXT NOT NULL DEFAULT '',
    tool_calls        INTEGER NOT NULL DEFAULT 0 CHECK (tool_calls >= 0),
    attempts          INTEGER NOT NULL DEFAULT 0 CHECK (attempts >= 0),
    lease_until       TIMESTAMPTZ,
    created_at        TIMESTAMPTZ NOT NULL,
    expires_at        TIMESTAMPTZ NOT NULL,
    PRIMARY KEY (owner_id, conversation_id, id)
);

ALTER TABLE harness.agent_chat_runs ADD COLUMN IF NOT EXISTS updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW();

CREATE INDEX IF NOT EXISTS agent_chat_runs_queue
    ON harness.agent_chat_runs (created_at, owner_id) WHERE status IN ('queued','running','waiting');
CREATE INDEX IF NOT EXISTS agent_chat_runs_expiration
    ON harness.agent_chat_runs (expires_at);
CREATE INDEX IF NOT EXISTS agent_chat_runs_owner_activity
    ON harness.agent_chat_runs (owner_id, conversation_id, updated_at DESC, created_at DESC);

ALTER TABLE harness.google_tokens ADD COLUMN IF NOT EXISTS google_subject TEXT NOT NULL DEFAULT '';
ALTER TABLE harness.oauth_states ADD COLUMN IF NOT EXISTS expected_google_account BYTEA;
ALTER TABLE harness.oauth_states ADD COLUMN IF NOT EXISTS expected_chat_conversation UUID;
ALTER TABLE harness.oauth_states ADD COLUMN IF NOT EXISTS expected_chat_run UUID;

-- Reconnect can advance an expired grant exactly once while retaining the original
-- provider account and scopes. Disconnect + connect advances twice.
CREATE OR REPLACE VIEW harness.agent_chat_run_access AS
SELECT j.owner_id, j.conversation_id, j.id,
    d.user_id IS NULL AND CASE
        WHEN j.profile_revision IS NULL THEN NOT COALESCE(p.ai_context_consent, false)
        ELSE COALESCE(p.ai_context_consent AND p.updated_at=j.profile_revision, false)
             AND COALESCE(u.generation, 0)=j.google_epoch
             AND (j.google_scopes='[]'::jsonb OR COALESCE(
                    g.generation=j.google_epoch AND g.scopes @> j.google_scopes, false))
             AND (j.google_account IS NULL OR COALESCE(
                    j.google_account=sha256(convert_to(g.google_subject, 'UTF8')), false))
    END AS allowed,
    d.user_id IS NULL AND j.status='waiting' AND COALESCE(
        p.ai_context_consent AND p.updated_at=j.profile_revision
        AND u.generation=j.google_epoch+1 AND g.generation=u.generation
        AND j.google_account=sha256(convert_to(g.google_subject, 'UTF8'))
        AND j.google_scopes @> (g.scopes - 'openid' - 'email') AND g.scopes @> j.google_scopes,
        false
    ) AS reconnected
FROM harness.agent_chat_runs j
LEFT JOIN harness.profiles p ON p.user_id=j.owner_id
LEFT JOIN harness.user_generations u ON u.user_id=j.owner_id
LEFT JOIN harness.google_tokens g ON g.user_id=j.owner_id
LEFT JOIN harness.account_deletion_requests d ON d.user_id=j.owner_id;
