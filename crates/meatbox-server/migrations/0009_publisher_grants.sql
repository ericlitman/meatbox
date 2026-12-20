CREATE TABLE publisher_grants (
    grant_id TEXT PRIMARY KEY,
    account_id TEXT NOT NULL REFERENCES accounts,
    environment_id TEXT NOT NULL CHECK(length(trim(environment_id))>0),
    secret_hash BLOB NOT NULL CHECK(length(secret_hash)=32),
    allow_all_projects INTEGER NOT NULL CHECK(allow_all_projects IN (0,1)),
    project_ids_json TEXT NOT NULL CHECK(
        json_valid(project_ids_json) AND json_type(project_ids_json)='array'
        AND (json_array_length(project_ids_json)=0)=allow_all_projects
    ),
    created_at INTEGER NOT NULL,
    expires_at INTEGER NOT NULL,
    used_at INTEGER,
    issuing_credential_id TEXT NOT NULL REFERENCES credentials
);
INSERT INTO schema_migrations VALUES (9);
