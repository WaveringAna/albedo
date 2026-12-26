CREATE INDEX IF NOT EXISTS sessions_started_by ON sessions(started_by) WHERE started_by IS NOT NULL
