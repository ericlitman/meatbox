ALTER TABLE staged_uploads ADD COLUMN operation_kind TEXT;
INSERT INTO schema_migrations VALUES (4);
