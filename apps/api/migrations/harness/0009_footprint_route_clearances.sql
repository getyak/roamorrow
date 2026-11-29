CREATE TABLE IF NOT EXISTS harness.footprint_route_clearances (
    user_id uuid PRIMARY KEY,
    through_ms bigint NOT NULL CHECK (through_ms > 0)
);
