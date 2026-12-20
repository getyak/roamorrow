-- Count Agent provider attempts independently of the standalone web endpoint.
-- No destination, device identifier, transcript or search result is retained.
CREATE TABLE IF NOT EXISTS harness.companion_research_usage (
    account_id uuid NOT NULL REFERENCES harness.accounts(id) ON DELETE CASCADE,
    utc_day date NOT NULL,
    provider text NOT NULL CHECK (provider IN ('tavily', 'tikhub')),
    calls bigint NOT NULL CHECK (calls > 0),
    PRIMARY KEY (account_id, utc_day, provider)
);
