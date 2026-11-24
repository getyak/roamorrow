ALTER TABLE harness.footprint_oauth_sessions
    ADD COLUMN IF NOT EXISTS day_replay boolean NOT NULL DEFAULT false;
