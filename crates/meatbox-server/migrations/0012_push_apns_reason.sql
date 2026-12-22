ALTER TABLE push_registrations ADD COLUMN last_apns_reason TEXT;
INSERT INTO schema_migrations VALUES (12);
