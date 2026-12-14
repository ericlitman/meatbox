CREATE TABLE push_registrations (
    account_id TEXT NOT NULL,
    credential_id TEXT NOT NULL,
    device_id TEXT NOT NULL,
    platform TEXT NOT NULL CHECK(platform IN ('ios','macos')),
    environment TEXT NOT NULL CHECK(environment IN ('sandbox','production')),
    token_hex TEXT,
    push_enabled INTEGER NOT NULL DEFAULT 1,
    preview_mode TEXT NOT NULL DEFAULT 'generic' CHECK(preview_mode IN ('generic','hidden')),
    quiet_artifacts_muted INTEGER NOT NULL DEFAULT 1,
    rotated_at INTEGER NOT NULL,
    registered_at INTEGER NOT NULL,
    revoked_at INTEGER,
    last_apns_accepted_at INTEGER,
    last_apns_status INTEGER,
    PRIMARY KEY(account_id, credential_id),
    UNIQUE(platform, environment, token_hex),
    FOREIGN KEY(account_id, credential_id) REFERENCES credentials(account_id, credential_id)
);
CREATE TABLE push_active_reviews (
    account_id TEXT NOT NULL,
    credential_id TEXT NOT NULL,
    request_id TEXT NOT NULL,
    lease_expires_at INTEGER NOT NULL,
    PRIMARY KEY(account_id, credential_id),
    FOREIGN KEY(account_id, credential_id) REFERENCES credentials(account_id, credential_id)
);
CREATE TABLE push_deliveries (
    account_id TEXT NOT NULL,
    credential_id TEXT NOT NULL,
    request_id TEXT NOT NULL REFERENCES notification_intents ON DELETE CASCADE,
    event_seq INTEGER NOT NULL,
    PRIMARY KEY(account_id, credential_id, request_id),
    FOREIGN KEY(account_id, credential_id) REFERENCES push_registrations ON DELETE CASCADE
);
CREATE VIEW actionable_requests AS
    SELECT request_id, account_id, current_revision FROM active_requests
    WHERE request_json->>'$.revision.state'='open'
      AND request_json->>'$.interaction.kind'!='artifact'
      AND (request_json->>'$.revision.expiresAt' IS NULL
           OR julianday(request_json->>'$.revision.expiresAt') > julianday('now'));
CREATE VIEW notifiable_requests AS
    SELECT request_id, account_id, current_revision,
        request_json->>'$.revision.updatedAt' AS updated_at,
        request_json->>'$.interaction.kind'='artifact' AS artifact
    FROM active_requests
    WHERE request_json->>'$.revision.state' IN ('open','reference')
      AND (request_json->>'$.revision.expiresAt' IS NULL
           OR julianday(request_json->>'$.revision.expiresAt') > julianday('now'));
ALTER TABLE requests ADD COLUMN replacement_request_id TEXT REFERENCES requests;
INSERT INTO schema_migrations VALUES (3);
