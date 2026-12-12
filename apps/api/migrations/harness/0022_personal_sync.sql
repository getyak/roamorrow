-- The encrypted payload includes record keys, values and removal markers.
CREATE TABLE IF NOT EXISTS harness.personal_sync (
    user_id uuid NOT NULL,
    domain text NOT NULL CHECK (domain IN ('places','preferences','trips','notes')),
    revision bigint NOT NULL CHECK (revision > 0),
    payload bytea NOT NULL,
    PRIMARY KEY (user_id, domain)
);
