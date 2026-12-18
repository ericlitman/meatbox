ALTER TABLE pending_bootstrap ADD COLUMN claim_public_key BLOB;
ALTER TABLE pending_bootstrap ADD COLUMN claim_expires_at INTEGER CHECK (
    (claim_public_key IS NULL AND claim_expires_at IS NULL) OR
    (typeof(claim_public_key)='blob' AND length(claim_public_key)=32
     AND typeof(claim_expires_at)='integer' AND claim_expires_at=created_at+300)
);
ALTER TABLE pair_requests ADD COLUMN purpose TEXT NOT NULL DEFAULT 'owner_device'
    CHECK (purpose IN ('owner_device','publisher','workflow_publisher'));
ALTER TABLE pair_requests ADD COLUMN environment_id TEXT CHECK (
    (purpose='owner_device' AND environment_id IS NULL) OR
    (purpose<>'owner_device' AND environment_id IS NOT NULL AND length(trim(environment_id))>0)
);
ALTER TABLE pair_requests ADD COLUMN approved_project_ids_json TEXT CHECK (
    (approved_project_ids_json IS NULL AND
        (purpose='owner_device' OR status NOT IN ('approved','completed'))) OR
    (purpose<>'owner_device' AND status IN ('approved','completed')
        AND approved_project_ids_json IS NOT NULL AND json_valid(approved_project_ids_json)
        AND json_array_length(approved_project_ids_json)>0)
);
ALTER TABLE credentials ADD COLUMN workflow_environment_id TEXT CHECK (
    workflow_environment_id IS NULL OR
    (kind='publisher' AND allow_all_projects=0 AND length(trim(workflow_environment_id))>0)
);
INSERT INTO schema_migrations VALUES (8);
