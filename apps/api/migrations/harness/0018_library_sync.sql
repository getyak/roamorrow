CREATE TABLE IF NOT EXISTS harness.library_mutations (
    owner_id uuid NOT NULL REFERENCES harness.accounts(id) ON DELETE CASCADE,
    mutation_id uuid NOT NULL,
    request_digest bytea NOT NULL,
    PRIMARY KEY (owner_id, mutation_id)
);

CREATE TABLE IF NOT EXISTS harness.library_records (
    owner_id uuid NOT NULL REFERENCES harness.accounts(id) ON DELETE CASCADE,
    kind text NOT NULL CHECK (kind IN ('favorite', 'completion', 'itinerary')),
    record_id text NOT NULL,
    modified_at timestamptz NOT NULL,
    mutation_id uuid NOT NULL,
    payload jsonb NOT NULL,
    change_id bigint GENERATED ALWAYS AS IDENTITY,
    PRIMARY KEY (owner_id, kind, record_id)
);

CREATE INDEX IF NOT EXISTS library_records_pull ON harness.library_records(owner_id, change_id);
