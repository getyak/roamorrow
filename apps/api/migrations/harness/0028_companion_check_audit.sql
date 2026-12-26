-- One wake-up must be answerable afterwards: which tools ran, which runtime
-- decided, and which device the alert was queued for. No model reasoning and
-- no user text is stored in the clear.
ALTER TABLE harness.companion_check_results
  ADD COLUMN IF NOT EXISTS trace_enc BYTEA,
  ADD COLUMN IF NOT EXISTS runtime TEXT NOT NULL DEFAULT '',
  ADD COLUMN IF NOT EXISTS push_device UUID;
