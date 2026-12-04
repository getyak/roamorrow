CREATE TABLE IF NOT EXISTS harness.accounts (
    id uuid PRIMARY KEY,
    email text NOT NULL UNIQUE CHECK (email = lower(btrim(email))),
    email_verified_at timestamptz NOT NULL,
    password_hash text,
    apple_subject text UNIQUE,
    disabled_at timestamptz,
    CHECK (password_hash IS NOT NULL OR apple_subject IS NOT NULL)
);

CREATE TABLE IF NOT EXISTS harness.account_sessions (
    id bytea PRIMARY KEY,
    account_id uuid NOT NULL REFERENCES harness.accounts(id) ON DELETE CASCADE,
    access_digest bytea NOT NULL UNIQUE,
    access_expires_at timestamptz NOT NULL,
    refresh_digest bytea NOT NULL,
    expires_at timestamptz NOT NULL,
    revoked_at timestamptz
);
CREATE INDEX IF NOT EXISTS account_sessions_expiry ON harness.account_sessions(expires_at);

CREATE TABLE IF NOT EXISTS harness.account_rotated_tokens (
    refresh_digest bytea PRIMARY KEY,
    access_digest bytea NOT NULL UNIQUE,
    session_id bytea NOT NULL REFERENCES harness.account_sessions(id) ON DELETE CASCADE
);
CREATE INDEX IF NOT EXISTS account_rotated_tokens_session ON harness.account_rotated_tokens(session_id);

CREATE TABLE IF NOT EXISTS harness.account_apple_challenges (
    digest bytea PRIMARY KEY,
    expires_at timestamptz NOT NULL
);
CREATE INDEX IF NOT EXISTS account_apple_challenges_expiry ON harness.account_apple_challenges(expires_at);
