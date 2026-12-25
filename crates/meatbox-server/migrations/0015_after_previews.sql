ALTER TABLE accounts ADD COLUMN show_real_after_previews INTEGER NOT NULL DEFAULT 1
    CHECK(show_real_after_previews IN (0,1));
UPDATE accounts SET config_version=config_version+1;
INSERT INTO schema_migrations VALUES (15);
