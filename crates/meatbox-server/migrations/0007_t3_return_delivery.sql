CREATE UNIQUE INDEX request_account ON requests(account_id, request_id);
CREATE UNIQUE INDEX event_account ON delivery_events(account_id, event_id, conversation_id);
ALTER TABLE requests ADD COLUMN t3_project_id TEXT;

CREATE TABLE t3_binding_challenges (
    account_id TEXT NOT NULL,
    challenge_digest TEXT NOT NULL,
    installation_id TEXT NOT NULL,
    credential_id TEXT NOT NULL,
    t3_project_id TEXT NOT NULL,
    conversation_id TEXT NOT NULL,
    request_id TEXT NOT NULL,
    revision INTEGER NOT NULL,
    expected_route_version INTEGER NOT NULL,
    expires_at INTEGER NOT NULL,
    consumed_at INTEGER,
    cleanup_task_id TEXT,
    cleanup_fingerprint TEXT,
    PRIMARY KEY(account_id, challenge_digest),
    FOREIGN KEY(account_id, installation_id)
        REFERENCES t3_installations(account_id, installation_id),
    FOREIGN KEY(account_id, credential_id) REFERENCES credentials(account_id, credential_id),
    FOREIGN KEY(account_id, conversation_id) REFERENCES conversation_routes,
    FOREIGN KEY(account_id, request_id) REFERENCES requests(account_id, request_id),
    FOREIGN KEY(request_id, revision) REFERENCES request_revisions
);

CREATE TABLE t3_return_bindings (
    account_id TEXT NOT NULL,
    conversation_id TEXT NOT NULL,
    route_version INTEGER NOT NULL,
    installation_id TEXT NOT NULL,
    t3_project_id TEXT NOT NULL,
    thread_id TEXT NOT NULL,
    task_id TEXT NOT NULL,
    task_fingerprint TEXT NOT NULL,
    runtime_mode TEXT,
    interaction_mode TEXT,
    max_delivery_age_minutes INTEGER,
    dedupe_verified INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY(account_id, conversation_id, route_version),
    FOREIGN KEY(account_id, conversation_id) REFERENCES conversation_routes,
    FOREIGN KEY(account_id, installation_id)
        REFERENCES t3_installations(account_id, installation_id)
);

CREATE TABLE t3_delivery_attempts (
    account_id TEXT NOT NULL,
    event_id TEXT NOT NULL,
    conversation_id TEXT NOT NULL,
    route_version INTEGER NOT NULL,
    grant_generation TEXT,
    direct INTEGER,
    first_possible_send_at INTEGER,
    wake_digest TEXT,
    message_id TEXT,
    run_id TEXT,
    hold_reason TEXT,
    PRIMARY KEY(account_id, event_id),
    FOREIGN KEY(account_id, event_id, conversation_id)
        REFERENCES delivery_events(account_id, event_id, conversation_id),
    FOREIGN KEY(account_id, conversation_id, route_version) REFERENCES t3_return_bindings
);
INSERT INTO schema_migrations VALUES (7);
