-- albedo: add-columns
ALTER TABLE transcript ADD COLUMN summary_indexed INTEGER NOT NULL DEFAULT 0;
ALTER TABLE transcript ADD COLUMN progress_call_id TEXT;
ALTER TABLE transcript ADD COLUMN tool_title TEXT;
ALTER TABLE transcript ADD COLUMN tool_failed INTEGER;
ALTER TABLE transcript ADD COLUMN produced_by INTEGER;
ALTER TABLE transcript ADD COLUMN first_sent_by INTEGER;
