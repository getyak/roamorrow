CREATE TABLE IF NOT EXISTS harness.companion_workspace_owners (
    user_id text PRIMARY KEY,
    generation uuid NOT NULL
);

CREATE TABLE IF NOT EXISTS harness.companion_workspace_devices (
    user_id text NOT NULL REFERENCES harness.companion_workspace_owners(user_id) ON DELETE CASCADE,
    device_id uuid NOT NULL,
    payload bytea NOT NULL,
    updated_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    PRIMARY KEY (user_id, device_id)
);
