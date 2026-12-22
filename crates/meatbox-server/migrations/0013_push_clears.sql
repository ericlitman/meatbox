CREATE TABLE push_clears (
    account_id TEXT NOT NULL,
    credential_id TEXT NOT NULL,
    request_id TEXT NOT NULL REFERENCES requests ON DELETE CASCADE,
    revision INTEGER NOT NULL,
    event_seq INTEGER NOT NULL,
    updated_at TEXT NOT NULL,
    PRIMARY KEY(account_id, credential_id, request_id),
    FOREIGN KEY(account_id, credential_id) REFERENCES push_registrations ON DELETE CASCADE
);
INSERT INTO schema_migrations VALUES (13);
