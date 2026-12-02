CREATE TABLE IF NOT EXISTS harness.agent_memory_owners (
    user_id uuid PRIMARY KEY,
    generation uuid NOT NULL
);

CREATE TABLE IF NOT EXISTS harness.agent_memory_turns (
    user_id uuid NOT NULL REFERENCES harness.agent_memory_owners (user_id) ON DELETE CASCADE,
    session_id text NOT NULL,
    turn_id uuid NOT NULL,
    occurred_at timestamptz NOT NULL,
    payload bytea NOT NULL,
    PRIMARY KEY (user_id, session_id, turn_id)
);

CREATE TABLE IF NOT EXISTS harness.agent_memory_forgotten_sessions (
    user_id uuid NOT NULL REFERENCES harness.agent_memory_owners (user_id) ON DELETE CASCADE,
    session_id text NOT NULL,
    PRIMARY KEY (user_id, session_id)
);

REVOKE ALL ON harness.agent_memory_owners, harness.agent_memory_turns,
    harness.agent_memory_forgotten_sessions FROM PUBLIC;
