-- albedo: add-columns
ALTER TABLE sessions ADD COLUMN preview_text TEXT NOT NULL DEFAULT '';
ALTER TABLE sessions ADD COLUMN preview_truncated INTEGER NOT NULL DEFAULT 0;
ALTER TABLE sessions ADD COLUMN preview_position INTEGER NOT NULL DEFAULT 0;
ALTER TABLE sessions ADD COLUMN transcript_count INTEGER;
ALTER TABLE sessions ADD COLUMN title_by_model INTEGER NOT NULL DEFAULT 0;
ALTER TABLE sessions ADD COLUMN auto_title_attempted INTEGER NOT NULL DEFAULT 0;
ALTER TABLE sessions ADD COLUMN acp INTEGER NOT NULL DEFAULT 0;
ALTER TABLE sessions ADD COLUMN acp_overlay_identities TEXT NOT NULL DEFAULT '[]';
