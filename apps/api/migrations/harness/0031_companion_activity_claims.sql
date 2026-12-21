-- Skip unchanged countdowns and fence late APNs responses after a rebind.
ALTER TABLE harness.companion_check_activities
  ADD COLUMN IF NOT EXISTS checked_revision BIGINT,
  ADD COLUMN IF NOT EXISTS claim_id UUID;
