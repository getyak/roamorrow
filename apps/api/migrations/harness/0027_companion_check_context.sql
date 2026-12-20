-- Independent opt-in from Daily Brief. Each queued alert targets one binding.
CREATE TABLE IF NOT EXISTS harness.companion_check_devices (
  owner_id TEXT NOT NULL, id UUID NOT NULL, binding UUID NOT NULL UNIQUE,
  token_hash BYTEA NOT NULL UNIQUE, token_enc BYTEA NOT NULL,
  environment TEXT NOT NULL, expires_at TIMESTAMPTZ NOT NULL,
  PRIMARY KEY(owner_id,id)
);
ALTER TABLE harness.companion_check_results
  ADD COLUMN IF NOT EXISTS push_state TEXT NOT NULL DEFAULT '',
  ADD COLUMN IF NOT EXISTS push_binding UUID,
  ADD COLUMN IF NOT EXISTS retry_at TIMESTAMPTZ,
  ADD COLUMN IF NOT EXISTS context_enc BYTEA,
  ADD COLUMN IF NOT EXISTS feedback_enc BYTEA,
  ADD COLUMN IF NOT EXISTS feedback_at TIMESTAMPTZ;
CREATE INDEX IF NOT EXISTS companion_check_push_due ON harness.companion_check_results(retry_at)
  WHERE push_state IN ('pending','sending');
CREATE INDEX IF NOT EXISTS companion_check_history ON harness.companion_check_results(owner_id,occurred_at DESC)
  WHERE outcome IN ('chat','notify');
