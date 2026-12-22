ALTER TABLE notification_intents ADD COLUMN event_seq INTEGER;
CREATE TABLE live_sync_leases (
    account_id TEXT NOT NULL,
    credential_id TEXT NOT NULL,
    session_id TEXT NOT NULL,
    start_seq INTEGER NOT NULL,
    acked_seq INTEGER NOT NULL,
    lease_expires_at_ms INTEGER NOT NULL,
    PRIMARY KEY(account_id, credential_id),
    FOREIGN KEY(account_id, credential_id) REFERENCES credentials(account_id, credential_id)
        ON DELETE CASCADE
);
INSERT INTO schema_migrations VALUES (10);
