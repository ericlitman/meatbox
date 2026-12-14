CREATE TABLE blobs (
    account_id TEXT NOT NULL REFERENCES accounts,
    sha256_hex TEXT NOT NULL,
    byte_size INTEGER NOT NULL CHECK(byte_size >= 0),
    PRIMARY KEY(account_id, sha256_hex)
);
CREATE TABLE staged_uploads (
    upload_id TEXT PRIMARY KEY,
    account_id TEXT NOT NULL,
    project_id TEXT NOT NULL,
    credential_id TEXT NOT NULL,
    sha256_hex TEXT NOT NULL,
    byte_size INTEGER NOT NULL CHECK(byte_size >= 0),
    status TEXT NOT NULL CHECK(status IN ('pending','uploaded','attached','aborted')),
    expires_at INTEGER NOT NULL,
    FOREIGN KEY(account_id, project_id) REFERENCES projects(account_id, project_id),
    FOREIGN KEY(account_id, credential_id) REFERENCES credentials(account_id, credential_id)
);
CREATE INDEX upload_pins ON staged_uploads(account_id, sha256_hex, status, expires_at);

CREATE TABLE conversation_routes (
    account_id TEXT NOT NULL,
    conversation_id TEXT NOT NULL,
    route_version INTEGER NOT NULL,
    owner_consumer_id TEXT NOT NULL,
    credential_id TEXT NOT NULL,
    transport TEXT NOT NULL,
    verified_conversation_link TEXT,
    webhook_url TEXT,
    PRIMARY KEY(account_id, conversation_id),
    FOREIGN KEY(account_id, credential_id) REFERENCES credentials(account_id, credential_id)
);
CREATE TABLE requests (
    request_id TEXT PRIMARY KEY,
    account_id TEXT NOT NULL,
    project_id TEXT NOT NULL,
    publisher_id TEXT NOT NULL,
    conversation_id TEXT NOT NULL,
    current_revision INTEGER NOT NULL,
    updated_at_ns INTEGER NOT NULL DEFAULT 0,
    outcome_event_id TEXT REFERENCES delivery_events DEFERRABLE INITIALLY DEFERRED,
    FOREIGN KEY(account_id, conversation_id) REFERENCES conversation_routes,
    FOREIGN KEY(account_id, project_id) REFERENCES projects(account_id, project_id),
    FOREIGN KEY(account_id, publisher_id) REFERENCES credentials(account_id, credential_id)
);
CREATE TABLE request_revisions (
    request_id TEXT NOT NULL REFERENCES requests,
    revision INTEGER NOT NULL,
    request_json TEXT NOT NULL CHECK(json_valid(request_json)),
    published INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY(request_id, revision)
);
CREATE TABLE request_revision_blobs (
    request_id TEXT NOT NULL,
    revision INTEGER NOT NULL,
    account_id TEXT NOT NULL,
    sha256_hex TEXT NOT NULL,
    PRIMARY KEY(request_id, revision, sha256_hex),
    FOREIGN KEY(request_id, revision) REFERENCES request_revisions ON DELETE RESTRICT,
    FOREIGN KEY(account_id, sha256_hex) REFERENCES blobs ON DELETE RESTRICT
);
CREATE TABLE idempotency_keys (
    account_id TEXT NOT NULL,
    project_id TEXT NOT NULL,
    caller_scope TEXT NOT NULL,
    operation_kind TEXT NOT NULL,
    idempotency_key TEXT NOT NULL,
    digest BLOB NOT NULL,
    result_json TEXT NOT NULL,
    PRIMARY KEY(account_id, caller_scope, operation_kind, idempotency_key)
);
CREATE TABLE delivery_events (
    event_id TEXT PRIMARY KEY,
    account_id TEXT NOT NULL,
    request_id TEXT NOT NULL REFERENCES requests,
    owner_consumer_id TEXT NOT NULL,
    credential_id TEXT NOT NULL,
    conversation_id TEXT NOT NULL,
    supersedes_event_id TEXT REFERENCES delivery_events,
    payload_json TEXT NOT NULL,
    delivery TEXT NOT NULL DEFAULT 'saved'
        CHECK(delivery IN ('saved','transportAccepted','acknowledged','retired')),
    attempt_count INTEGER NOT NULL DEFAULT 0,
    next_retry_at INTEGER NOT NULL DEFAULT 0,
    last_error TEXT,
    transport_accepted_at INTEGER,
    lease_until INTEGER,
    lease_id TEXT,
    FOREIGN KEY(account_id, conversation_id) REFERENCES conversation_routes,
    FOREIGN KEY(account_id, credential_id) REFERENCES credentials(account_id, credential_id)
);
CREATE UNIQUE INDEX initial_answer ON delivery_events(request_id)
    WHERE supersedes_event_id IS NULL AND json_extract(payload_json,'$.kind')='answer';
CREATE INDEX request_events ON delivery_events(request_id);
CREATE INDEX pending_events ON delivery_events(account_id, delivery, next_retry_at);
CREATE TABLE clarifications (
    question_event_id TEXT PRIMARY KEY REFERENCES delivery_events,
    request_id TEXT NOT NULL REFERENCES requests,
    reply_json TEXT
);
CREATE TABLE notification_intents (
    request_id TEXT PRIMARY KEY,
    revision INTEGER NOT NULL,
    FOREIGN KEY(request_id, revision) REFERENCES request_revisions
);
CREATE TABLE drafts (
    account_id TEXT NOT NULL REFERENCES accounts,
    request_id TEXT NOT NULL,
    base_revision INTEGER NOT NULL,
    branch_id TEXT NOT NULL,
    draft_version INTEGER NOT NULL,
    edited_version INTEGER NOT NULL DEFAULT 0,
    draft_json TEXT CHECK(draft_json IS NULL OR json_type(draft_json)='object'),
    CHECK(edited_version <= draft_version),
    PRIMARY KEY(account_id, request_id, base_revision, branch_id),
    FOREIGN KEY(request_id, base_revision) REFERENCES request_revisions
);
CREATE TABLE cursor_log (
    seq INTEGER PRIMARY KEY AUTOINCREMENT,
    account_id TEXT NOT NULL REFERENCES accounts,
    change_json TEXT NOT NULL
);
CREATE VIRTUAL TABLE requests_fts USING fts5(
    request_id UNINDEXED, account_id UNINDEXED, project_id UNINDEXED,
    title, summary, question, labels, outcome, tokenize='unicode61'
);
CREATE VIEW active_requests AS
    SELECT r.*, v.request_json, v.published,
        (SELECT delivery FROM delivery_events e WHERE e.request_id=r.request_id
         ORDER BY e.rowid DESC LIMIT 1) AS delivery_state
    FROM requests r JOIN request_revisions v
        ON v.request_id=r.request_id AND v.revision=r.current_revision;
CREATE VIEW revision_blobs AS
    SELECT b.account_id, b.sha256_hex, r.project_id, r.publisher_id, v.published
    FROM request_revision_blobs b
    JOIN request_revisions v ON v.request_id=b.request_id AND v.revision=b.revision
    JOIN requests r ON r.request_id=b.request_id;
CREATE VIEW envelopes AS
    SELECT e.rowid AS seq, e.*, r.project_id,
        json_patch(json_object('eventId',event_id,'ownerConsumerId',owner_consumer_id,
            'conversationId',e.conversation_id,'delivery',delivery,'payload',json(payload_json)),
            json_object('supersedesEventId',supersedes_event_id)) AS event_json
    FROM delivery_events e JOIN requests r USING(request_id, account_id);
INSERT INTO schema_migrations VALUES (2);
