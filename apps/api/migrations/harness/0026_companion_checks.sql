-- One lease per check. Edits invalidate in-flight decisions. No user text in indexes.
CREATE TABLE IF NOT EXISTS harness.companion_checks (
 owner_id TEXT NOT NULL, id UUID NOT NULL, conversation_id UUID NOT NULL,
 revision BIGINT NOT NULL, settings_enc BYTEA NOT NULL,
 due TIMESTAMPTZ, lease UUID, leased_until TIMESTAMPTZ,
 PRIMARY KEY(owner_id,id)
);
CREATE INDEX IF NOT EXISTS companion_checks_due ON harness.companion_checks(due) WHERE due IS NOT NULL;
CREATE TABLE IF NOT EXISTS harness.companion_check_results (
 owner_id TEXT NOT NULL, check_id UUID NOT NULL, id UUID NOT NULL, revision BIGINT NOT NULL,
 occurred_at TIMESTAMPTZ NOT NULL, outcome TEXT NOT NULL, local_reminder BOOLEAN NOT NULL DEFAULT FALSE, seen BOOLEAN NOT NULL DEFAULT FALSE,
 PRIMARY KEY(owner_id,id), UNIQUE(owner_id,check_id,revision),
 FOREIGN KEY(owner_id,check_id) REFERENCES harness.companion_checks(owner_id,id) ON DELETE CASCADE
);
