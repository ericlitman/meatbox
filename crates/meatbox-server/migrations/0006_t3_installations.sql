CREATE TABLE t3_installations (
    account_id TEXT NOT NULL,
    installation_id TEXT PRIMARY KEY,
    environment_id TEXT NOT NULL,
    credential_id TEXT NOT NULL UNIQUE,
    created_at TEXT NOT NULL,
    updated_at TEXT NOT NULL,
    revoked_at TEXT,
    UNIQUE(account_id, installation_id),
    FOREIGN KEY(account_id, credential_id) REFERENCES credentials(account_id, credential_id)
);
CREATE UNIQUE INDEX active_t3_environment ON t3_installations(account_id, environment_id)
    WHERE revoked_at IS NULL;
CREATE TABLE t3_installation_projects (
    account_id TEXT NOT NULL,
    installation_id TEXT NOT NULL,
    t3_project_id TEXT NOT NULL,
    project_id TEXT NOT NULL,
    PRIMARY KEY(installation_id, t3_project_id),
    FOREIGN KEY(account_id, installation_id)
        REFERENCES t3_installations(account_id, installation_id),
    FOREIGN KEY(account_id, project_id) REFERENCES projects(account_id, project_id)
);
CREATE TABLE t3_scheduled_tasks (
    installation_id TEXT NOT NULL REFERENCES t3_installations,
    task_id TEXT NOT NULL,
    expected_json TEXT NOT NULL,
    PRIMARY KEY(installation_id, task_id)
);
CREATE TABLE t3_installation_requests (
    installation_id TEXT NOT NULL REFERENCES t3_installations,
    request_id TEXT NOT NULL,
    t3_project_id TEXT,
    PRIMARY KEY(installation_id, request_id)
);
CREATE TRIGGER revoke_t3_installation AFTER UPDATE OF revoked_at ON credentials
    WHEN NEW.revoked_at IS NOT NULL
BEGIN
    UPDATE t3_installations SET revoked_at=NEW.revoked_at, updated_at=NEW.revoked_at
        WHERE credential_id=NEW.credential_id;
END;
INSERT INTO schema_migrations VALUES (6);
