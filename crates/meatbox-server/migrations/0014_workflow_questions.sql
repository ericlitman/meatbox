ALTER TABLE conversation_routes ADD COLUMN accepts_questions INTEGER NOT NULL DEFAULT 0
    CHECK(accepts_questions IN (0,1));
INSERT INTO schema_migrations VALUES (14);
