ALTER TABLE sessions ADD COLUMN known_instructions TEXT;
ALTER TABLE sessions ADD COLUMN known_context BLOB;
ALTER TABLE sessions ADD COLUMN known_tools TEXT;
ALTER TABLE sessions ADD COLUMN pinned_instructions TEXT;
ALTER TABLE sessions ADD COLUMN pinned_context BLOB;
ALTER TABLE sessions ADD COLUMN pinned_head INTEGER;
