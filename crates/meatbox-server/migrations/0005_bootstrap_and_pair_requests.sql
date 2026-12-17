ALTER TABLE accounts ADD COLUMN public_url_explicit INTEGER NOT NULL DEFAULT 0;
CREATE TABLE IF NOT EXISTS pending_bootstrap (
    account_id TEXT PRIMARY KEY REFERENCES accounts,
    proposal_id TEXT NOT NULL,
    managed_install_id TEXT NOT NULL,
    created_at INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS pair_requests (
    request_id TEXT PRIMARY KEY,
    account_id TEXT NOT NULL REFERENCES accounts,
    proposed_credential_id TEXT NOT NULL,
    proposed_token_hash BLOB NOT NULL,
    poll_secret_hash BLOB NOT NULL,
    device_name TEXT NOT NULL,
    status TEXT NOT NULL CHECK(status IN ('pending','approved','denied','completed')),
    created_at INTEGER NOT NULL,
    expires_at INTEGER NOT NULL,
    decided_at INTEGER,
    deciding_credential_id TEXT REFERENCES credentials
);
CREATE INDEX IF NOT EXISTS pending_requests ON pair_requests(account_id,status,expires_at);
INSERT OR IGNORE INTO schema_migrations VALUES (5);
