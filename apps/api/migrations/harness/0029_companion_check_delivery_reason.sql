-- A traveler who never got an alert must be able to tell "the companion chose
-- to stay quiet" from "the alert could not be delivered", and what restores it.
-- push_state stays the queue state; push_reason is the user-facing cause and
-- push_status keeps the APNs response code for the audit trail.
ALTER TABLE harness.companion_check_results
  ADD COLUMN IF NOT EXISTS push_reason TEXT NOT NULL DEFAULT '',
  ADD COLUMN IF NOT EXISTS push_status INTEGER;
