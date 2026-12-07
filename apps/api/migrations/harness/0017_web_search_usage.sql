CREATE TABLE IF NOT EXISTS harness.web_search_usage (
    account_id uuid NOT NULL REFERENCES harness.accounts(id) ON DELETE CASCADE,
    utc_day date NOT NULL,
    calls integer NOT NULL CHECK (calls BETWEEN 1 AND 100),
    PRIMARY KEY (account_id, utc_day)
);
