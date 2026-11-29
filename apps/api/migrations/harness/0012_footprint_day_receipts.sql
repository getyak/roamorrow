CREATE TABLE IF NOT EXISTS harness.footprint_day_receipt_transitions (
    user_id uuid NOT NULL,
    device_id uuid NOT NULL,
    day_start timestamptz NOT NULL,
    day_end timestamptz NOT NULL CHECK (day_end > day_start),
    state text NOT NULL CHECK (state IN ('pending', 'synced')),
    observed_at timestamptz NOT NULL CHECK (observed_at >= day_end),
    observed_through timestamptz NOT NULL CHECK (observed_through >= observed_at),
    received_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    PRIMARY KEY (user_id, day_start, day_end, device_id, observed_at)
);

REVOKE ALL ON harness.footprint_day_receipt_transitions FROM PUBLIC;
