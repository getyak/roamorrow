CREATE TABLE IF NOT EXISTS harness.calendar_coordination (
    id TEXT PRIMARY KEY,
    organizer_id TEXT NOT NULL,
    participant_id TEXT NOT NULL,
    expires_at TIMESTAMPTZ NOT NULL,
    payload JSONB NOT NULL,
    CHECK (organizer_id <> participant_id)
);

CREATE INDEX IF NOT EXISTS calendar_coordination_expiration
    ON harness.calendar_coordination (expires_at);

REVOKE ALL ON harness.calendar_coordination FROM PUBLIC;
ALTER TABLE harness.calendar_coordination ENABLE ROW LEVEL SECURITY;
ALTER TABLE harness.calendar_coordination FORCE ROW LEVEL SECURITY;

DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM pg_policies WHERE schemaname='harness' AND tablename='calendar_coordination'
          AND policyname='calendar_coordination_members'
    ) THEN
        CREATE POLICY calendar_coordination_members ON harness.calendar_coordination
          USING (current_setting('app.travel_owner', true) IN (organizer_id, participant_id))
          WITH CHECK (current_setting('app.travel_owner', true) IN (organizer_id, participant_id));
        CREATE POLICY calendar_coordination_expiration ON harness.calendar_coordination
          FOR DELETE USING (expires_at <= NOW());
    END IF;
END
$$;
