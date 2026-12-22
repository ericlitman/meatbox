ALTER TABLE push_registrations ADD COLUMN sounds_enabled INTEGER NOT NULL DEFAULT 1;
INSERT INTO schema_migrations VALUES (10);
