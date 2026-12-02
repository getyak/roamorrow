-- Existing registrations must be renewed before they can receive a push.
ALTER TABLE harness.daily_brief_devices
    ADD COLUMN IF NOT EXISTS binding_id uuid NOT NULL DEFAULT gen_random_uuid(),
    ADD COLUMN IF NOT EXISTS binding_expires_at timestamptz NOT NULL DEFAULT '-infinity';

-- A pending delivery without a binding id is obsolete.
ALTER TABLE harness.daily_brief_outbox
    ADD COLUMN IF NOT EXISTS device_binding_id uuid;
