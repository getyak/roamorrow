-- One default for interactive clients. Keep legacy conversation IDs intact:
-- they bind ciphertext, task grants and in-flight tool receipts.
ALTER TABLE harness.companion_conversations ADD COLUMN IF NOT EXISTS is_home boolean NOT NULL DEFAULT false;
CREATE UNIQUE INDEX IF NOT EXISTS companion_one_home ON harness.companion_conversations(owner_id) WHERE is_home;
ALTER TABLE harness.companion_messages
    ADD COLUMN IF NOT EXISTS sync_id bigint GENERATED ALWAYS AS IDENTITY,
    ADD COLUMN IF NOT EXISTS reply_to uuid;
CREATE INDEX IF NOT EXISTS companion_owner_sync ON harness.companion_messages(owner_id,sync_id);
