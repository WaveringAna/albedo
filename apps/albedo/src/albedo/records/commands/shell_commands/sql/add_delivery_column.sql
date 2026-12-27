-- albedo: add-columns
ALTER TABLE shell_commands ADD COLUMN delivery TEXT NOT NULL DEFAULT 'unknown';
