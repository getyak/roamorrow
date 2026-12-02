CREATE TABLE IF NOT EXISTS harness.daily_brief_schedules (
    owner_id text NOT NULL,
    id uuid NOT NULL,
    local_time text NOT NULL CHECK (local_time ~ '^[0-2][0-9]:[0-5][0-9]$'),
    time_zone text NOT NULL,
    destination text NOT NULL,
    include_footprints boolean NOT NULL,
    notify boolean NOT NULL,
    enabled boolean NOT NULL,
    revision bigint NOT NULL DEFAULT 1,
    next_run_at timestamptz,
    deleted_at timestamptz,
    PRIMARY KEY (owner_id, id)
);
CREATE INDEX IF NOT EXISTS daily_brief_schedules_due
    ON harness.daily_brief_schedules (next_run_at)
    WHERE enabled AND deleted_at IS NULL;

CREATE TABLE IF NOT EXISTS harness.daily_brief_privacy (
    owner_id text PRIMARY KEY,
    footprint_epoch bigint NOT NULL,
    account_closed boolean NOT NULL DEFAULT false
);

CREATE TABLE IF NOT EXISTS harness.daily_brief_occurrences (
    owner_id text NOT NULL,
    schedule_id uuid NOT NULL,
    local_date date NOT NULL,
    schedule_revision bigint NOT NULL,
    due_at timestamptz NOT NULL,
    available_at timestamptz NOT NULL,
    status text NOT NULL CHECK (status IN ('pending', 'running', 'completed', 'canceled', 'missed')),
    claim_token uuid,
    lease_until timestamptz,
    PRIMARY KEY (owner_id, schedule_id, local_date),
    FOREIGN KEY (owner_id, schedule_id) REFERENCES harness.daily_brief_schedules (owner_id, id)
);
CREATE INDEX IF NOT EXISTS daily_brief_occurrences_runnable
    ON harness.daily_brief_occurrences (available_at)
    WHERE status IN ('pending', 'running');

CREATE TABLE IF NOT EXISTS harness.daily_brief_reports (
    owner_id text NOT NULL,
    id uuid NOT NULL,
    schedule_id uuid,
    local_date date NOT NULL,
    time_zone text NOT NULL,
    destination text NOT NULL,
    include_footprints boolean NOT NULL,
    content jsonb NOT NULL,
    created_at timestamptz NOT NULL,
    PRIMARY KEY (owner_id, id),
    UNIQUE (owner_id, schedule_id, local_date),
    FOREIGN KEY (owner_id, schedule_id) REFERENCES harness.daily_brief_schedules (owner_id, id)
);
CREATE INDEX IF NOT EXISTS daily_brief_reports_history
    ON harness.daily_brief_reports (owner_id, created_at DESC, id);

CREATE TABLE IF NOT EXISTS harness.daily_brief_devices (
    id uuid PRIMARY KEY,
    owner_id text NOT NULL,
    token text NOT NULL,
    environment text NOT NULL CHECK (environment IN ('development', 'production')),
    enabled boolean NOT NULL,
    updated_at timestamptz NOT NULL
);
CREATE UNIQUE INDEX IF NOT EXISTS daily_brief_devices_token
    ON harness.daily_brief_devices (environment, token) WHERE enabled;
CREATE INDEX IF NOT EXISTS daily_brief_devices_owner
    ON harness.daily_brief_devices (owner_id) WHERE enabled;

CREATE TABLE IF NOT EXISTS harness.daily_brief_outbox (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    owner_id text NOT NULL,
    report_id uuid NOT NULL,
    device_id uuid NOT NULL,
    schedule_revision bigint NOT NULL,
    status text NOT NULL CHECK (status IN ('pending', 'sending', 'accepted', 'unknown', 'failed', 'skipped')),
    available_at timestamptz NOT NULL,
    expires_at timestamptz NOT NULL,
    attempt integer NOT NULL DEFAULT 0,
    claim_token uuid,
    lease_until timestamptz,
    UNIQUE (owner_id, report_id, device_id),
    FOREIGN KEY (owner_id, report_id) REFERENCES harness.daily_brief_reports (owner_id, id) ON DELETE CASCADE
);
CREATE INDEX IF NOT EXISTS daily_brief_outbox_pending
    ON harness.daily_brief_outbox (available_at) WHERE status IN ('pending', 'sending');

REVOKE ALL ON harness.daily_brief_schedules, harness.daily_brief_privacy, harness.daily_brief_occurrences,
    harness.daily_brief_reports, harness.daily_brief_devices, harness.daily_brief_outbox FROM PUBLIC;
