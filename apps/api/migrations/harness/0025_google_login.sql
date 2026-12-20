-- A trusted identity import or explicit account linking assigns the provider subject.
ALTER TABLE harness.accounts ADD COLUMN IF NOT EXISTS google_subject text;
CREATE UNIQUE INDEX IF NOT EXISTS accounts_google_subject ON harness.accounts(google_subject) WHERE google_subject IS NOT NULL;
CREATE TABLE IF NOT EXISTS harness.login_states (
    digest bytea PRIMARY KEY,
    expires_at timestamptz NOT NULL
);
