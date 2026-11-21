CREATE TABLE IF NOT EXISTS harness.account_deletion_requests (
    user_id text PRIMARY KEY,
    email text NOT NULL,
    requested_at timestamptz NOT NULL
);

REVOKE ALL ON harness.account_deletion_requests FROM PUBLIC;
