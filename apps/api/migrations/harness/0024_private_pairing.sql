-- Only the local CLI can mint invitations. Discarding an invitation never deletes an account.
CREATE TABLE IF NOT EXISTS harness.private_invitations (
    account_id uuid PRIMARY KEY REFERENCES harness.accounts(id) ON DELETE CASCADE,
    digest bytea NOT NULL UNIQUE,
    expires_at timestamptz NOT NULL
);
