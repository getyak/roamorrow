-- A Live Activity outlives the process that started it. Once the app stops
-- running, nothing local can move the island to a rescheduled time or take it
-- down when the traveler finishes the errand, so a pinned check registers its
-- own ActivityKit push token and the server keeps the island honest.
--
-- shown_due is what the island was last told. It exists so an unchanged task
-- never costs a push, and so a reschedule is detectable without diffing state.
CREATE TABLE IF NOT EXISTS harness.companion_check_activities (
  owner_id TEXT NOT NULL,
  activity_id UUID NOT NULL,
  check_id UUID NOT NULL,
  token_hash BYTEA NOT NULL UNIQUE,
  token_enc BYTEA NOT NULL,
  environment TEXT NOT NULL,
  shown_due TIMESTAMPTZ,
  ended BOOLEAN NOT NULL DEFAULT FALSE,
  claimed_until TIMESTAMPTZ,
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  PRIMARY KEY(owner_id, activity_id)
);
CREATE INDEX IF NOT EXISTS companion_check_activity_live
  ON harness.companion_check_activities(updated_at) WHERE NOT ended;
CREATE INDEX IF NOT EXISTS companion_check_activity_ended
  ON harness.companion_check_activities(updated_at) WHERE ended;
