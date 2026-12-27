-- albedo: add-columns
ALTER TABLE sessions ADD COLUMN desired_workspace TEXT;
ALTER TABLE sessions ADD COLUMN workspace_revision INTEGER NOT NULL DEFAULT 0;
ALTER TABLE sessions ADD COLUMN workspace_move_id TEXT;
