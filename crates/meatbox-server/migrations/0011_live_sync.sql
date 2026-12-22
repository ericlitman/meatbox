ALTER TABLE notification_intents ADD COLUMN event_seq INTEGER;
ALTER TABLE push_deliveries ADD COLUMN not_before_ms INTEGER NOT NULL DEFAULT 0;
CREATE TABLE live_sync_connections (
    account_id TEXT NOT NULL,
    credential_id TEXT NOT NULL,
    connection_id TEXT NOT NULL,
    expires_at_ms INTEGER NOT NULL,
    PRIMARY KEY(account_id, credential_id),
    FOREIGN KEY(account_id, credential_id) REFERENCES credentials(account_id, credential_id)
        ON DELETE CASCADE
);
INSERT INTO schema_migrations VALUES (11);
