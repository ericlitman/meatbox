CREATE TABLE IF NOT EXISTS schema_migrations (
    version INTEGER PRIMARY KEY
);
CREATE TABLE IF NOT EXISTS accounts (
    account_id TEXT PRIMARY KEY,
    display_name TEXT NOT NULL,
    signing_key BLOB NOT NULL,
    public_url TEXT NOT NULL,
    config_version INTEGER NOT NULL DEFAULT 1,
    compacted_before_seq INTEGER NOT NULL DEFAULT 0,
    migration_seq INTEGER NOT NULL DEFAULT 0,
    endpoint_migration_json TEXT
);
CREATE TABLE IF NOT EXISTS credentials (
    credential_id TEXT PRIMARY KEY,
    account_id TEXT NOT NULL REFERENCES accounts,
    kind TEXT NOT NULL CHECK(kind IN ('owner_device','publisher')),
    label TEXT NOT NULL,
    secret_hash BLOB NOT NULL,
    allowed_operations_json TEXT NOT NULL,
    allow_all_projects INTEGER NOT NULL,
    expires_at INTEGER,
    revoked_at TEXT,
    UNIQUE(account_id, credential_id)
);
CREATE TABLE IF NOT EXISTS projects (
    project_id TEXT PRIMARY KEY,
    account_id TEXT NOT NULL REFERENCES accounts,
    slug TEXT NOT NULL,
    display_name TEXT NOT NULL,
    mark TEXT,
    UNIQUE(account_id, project_id),
    UNIQUE(account_id, slug)
);
CREATE TABLE IF NOT EXISTS credential_project_grants (
    account_id TEXT NOT NULL,
    credential_id TEXT NOT NULL,
    project_id TEXT NOT NULL,
    PRIMARY KEY(credential_id, project_id),
    FOREIGN KEY(account_id, credential_id) REFERENCES credentials(account_id, credential_id),
    FOREIGN KEY(account_id, project_id) REFERENCES projects(account_id, project_id)
);
CREATE TABLE IF NOT EXISTS project_aliases (
    alias_id TEXT PRIMARY KEY,
    project_id TEXT NOT NULL REFERENCES projects,
    alias TEXT NOT NULL,
    UNIQUE(project_id, alias)
);
CREATE TABLE IF NOT EXISTS project_bindings (
    binding_id TEXT PRIMARY KEY,
    project_id TEXT NOT NULL REFERENCES projects,
    kind TEXT NOT NULL,
    value TEXT NOT NULL,
    environment_id TEXT,
    subtree_rel_path TEXT
);
CREATE UNIQUE INDEX IF NOT EXISTS unique_binding ON project_bindings (
    project_id, kind, value, ifnull(environment_id,''), ifnull(subtree_rel_path,'')
);
CREATE TABLE IF NOT EXISTS pairing_offers (
    offer_id TEXT PRIMARY KEY,
    account_id TEXT NOT NULL REFERENCES accounts,
    token_hash BLOB NOT NULL UNIQUE,
    short_code_hash BLOB UNIQUE,
    grants_json TEXT NOT NULL,
    expires_at INTEGER NOT NULL,
    attempts INTEGER NOT NULL DEFAULT 0,
    max_attempts INTEGER NOT NULL DEFAULT 5,
    used_at INTEGER
);
INSERT OR IGNORE INTO schema_migrations VALUES (1);
